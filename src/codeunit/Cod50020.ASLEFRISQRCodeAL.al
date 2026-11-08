codeunit 50020 "ASL.EFRIS.QRCodeAL"
{
    // QR Code generator written entirely in AL - no DLL, no web service, works on-prem and SaaS.
    //   * ISO/IEC 18004 QR Code, byte mode (UTF-8), error correction level M, versions 1-40
    //   * automatic mask selection (penalty rules N1-N4)
    //   * output: 1-bit monochrome BMP (in an RDLC layout set the image MIMEType to image/bmp)
    // The algorithm was verified module-for-module against the python-qrcode library and decoded with OpenCV.
    //
    // Usage:
    //   QRCodeAL.GenerateBmp(SalesInvoiceHeader."ASL.EFRIS.QRCode", 4, TempBlob);   // 4 px per QR module

    var
        Modules: array[177, 177] of Boolean;
        IsFunction: array[177, 177] of Boolean;
        ExpTable: array[256] of Integer;
        LogTable: array[256] of Integer;
        Pow2: array[31] of Integer;
        TextBytes: array[2400] of Integer;
        BitBuffer: array[29700] of Integer;
        DataCodewords: array[3706] of Integer;
        AllCodewords: array[3706] of Integer;
        EccCodewords: array[50, 30] of Integer;
        BlockOffset: array[50] of Integer;
        BlockLength: array[50] of Integer;
        Divisor: array[30] of Integer;
        Remainder: array[30] of Integer;
        TextByteCount: Integer;
        BitCount: Integer;
        CodewordCount: Integer;
        QRVersion: Integer;
        QRSize: Integer;
        Initialized: Boolean;
        // error correction level M, index = version 1..40
        EccPerBlockTxt: Label '10,16,26,18,24,16,18,22,22,26,30,22,22,24,24,28,28,26,26,26,26,28,28,28,28,28,28,28,28,28,28,28,28,28,28,28,28,28,28,28', Locked = true;
        NumBlocksTxt: Label '1,1,1,2,2,4,4,4,5,5,5,8,9,9,10,10,11,13,14,16,17,17,18,20,21,23,25,26,28,29,31,33,35,37,38,40,43,45,47,49', Locked = true;
        Pattern1Txt: Label '10111010000', Locked = true;
        Pattern2Txt: Label '00001011101', Locked = true;
        ErrTextTooLong: Label 'The text is too long for a QR code (%1 bytes).', Comment = '%1 = number of bytes';

    // ============================================================ public

    /// <summary>Encodes QRText and writes a monochrome BMP to TempBlob. ModuleSizePx = pixels per QR dot (e.g. 4).</summary>
    procedure GenerateBmp(QRText: Text; ModuleSizePx: Integer; var TempBlob: Codeunit "Temp Blob")
    var
        BmpOutStream: OutStream;
    begin
        Clear(TempBlob);
        if QRText = '' then
            exit;
        Encode(QRText);
        TempBlob.CreateOutStream(BmpOutStream);
        WriteBmp(BmpOutStream, ModuleSizePx, 4); // 4 modules quiet zone as required by the standard
    end;

    /// <summary>Encodes QRText into the module matrix (use GetSize/IsDark to render it yourself).</summary>
    procedure Encode(QRText: Text)
    var
        V: Integer;
        CharCountBits: Integer;
        CapacityBits: Integer;
        TerminatorBits: Integer;
        PadByte: Integer;
        i: Integer;
        j: Integer;
        Value: Integer;
        Mask: Integer;
        BestMask: Integer;
        Penalty: Integer;
        MinPenalty: Integer;
    begin
        Initialize();
        TextToUtf8(QRText);

        // smallest version that fits
        QRVersion := 0;
        for V := 1 to 40 do
            if QRVersion = 0 then begin
                if V <= 9 then
                    CharCountBits := 8
                else
                    CharCountBits := 16;
                if 4 + CharCountBits + 8 * TextByteCount <= NumDataCodewords(V) * 8 then
                    QRVersion := V;
            end;
        if QRVersion = 0 then
            Error(ErrTextTooLong, TextByteCount);
        QRSize := QRVersion * 4 + 17;

        // data bit stream: mode indicator, character count, data, terminator, padding
        CapacityBits := NumDataCodewords(QRVersion) * 8;
        BitCount := 0;
        AppendBits(4, 4); // 0100 = byte mode
        if QRVersion <= 9 then
            AppendBits(TextByteCount, 8)
        else
            AppendBits(TextByteCount, 16);
        for i := 1 to TextByteCount do
            AppendBits(TextBytes[i], 8);
        TerminatorBits := CapacityBits - BitCount;
        if TerminatorBits > 4 then
            TerminatorBits := 4;
        AppendBits(0, TerminatorBits);
        AppendBits(0, (8 - BitCount mod 8) mod 8);
        PadByte := 236; // 0xEC, 0x11 alternating
        while BitCount < CapacityBits do begin
            AppendBits(PadByte, 8);
            if PadByte = 236 then
                PadByte := 17
            else
                PadByte := 236;
        end;
        for i := 0 to (BitCount div 8) - 1 do begin
            Value := 0;
            for j := 0 to 7 do
                Value := Value * 2 + BitBuffer[i * 8 + j + 1];
            DataCodewords[i + 1] := Value;
        end;

        AddEccAndInterleave();

        Clear(Modules);
        Clear(IsFunction);
        DrawFunctionPatterns();
        DrawCodewords();

        // choose the mask with the lowest penalty
        MinPenalty := -1;
        BestMask := 0;
        for Mask := 0 to 7 do begin
            ApplyMask(Mask);
            DrawFormatBits(Mask);
            Penalty := GetPenalty();
            if (MinPenalty < 0) or (Penalty < MinPenalty) then begin
                BestMask := Mask;
                MinPenalty := Penalty;
            end;
            ApplyMask(Mask); // undo (XOR)
        end;
        ApplyMask(BestMask);
        DrawFormatBits(BestMask);
    end;

    procedure GetSize(): Integer
    begin
        exit(QRSize);
    end;

    procedure IsDark(X: Integer; Y: Integer): Boolean
    begin
        exit(Modules[Y + 1, X + 1]);
    end;

    // ============================================================ helpers

    local procedure Initialize()
    var
        i: Integer;
        X: Integer;
    begin
        if Initialized then
            exit;
        Pow2[1] := 1;
        for i := 2 to 31 do
            Pow2[i] := Pow2[i - 1] * 2;
        // GF(256) with primitive polynomial x^8 + x^4 + x^3 + x^2 + 1 (0x11D)
        X := 1;
        for i := 0 to 254 do begin
            ExpTable[i + 1] := X;
            LogTable[X + 1] := i;
            X := X * 2;
            if X >= 256 then
                X := XorBits(X, 285, 9);
        end;
        Initialized := true;
    end;

    local procedure XorBits(A: Integer; B: Integer; NumBits: Integer): Integer
    var
        i: Integer;
        Result: Integer;
    begin
        // AL has no bitwise operators on Integer
        Result := 0;
        for i := 1 to NumBits do
            if ((A div Pow2[i]) mod 2) <> ((B div Pow2[i]) mod 2) then
                Result += Pow2[i];
        exit(Result);
    end;

    local procedure GetBit(X: Integer; BitIndex: Integer): Boolean
    begin
        exit(((X div Pow2[BitIndex + 1]) mod 2) = 1);
    end;

    local procedure GfMul(A: Integer; B: Integer): Integer
    begin
        if (A = 0) or (B = 0) then
            exit(0);
        exit(ExpTable[((LogTable[A + 1] + LogTable[B + 1]) mod 255) + 1]);
    end;

    local procedure MaxInt(A: Integer; B: Integer): Integer
    begin
        if A > B then
            exit(A);
        exit(B);
    end;

    local procedure EccPerBlock(Version: Integer) Result: Integer
    begin
        Evaluate(Result, SelectStr(Version, EccPerBlockTxt));
    end;

    local procedure NumBlocks(Version: Integer) Result: Integer
    begin
        Evaluate(Result, SelectStr(Version, NumBlocksTxt));
    end;

    local procedure NumRawModules(Version: Integer): Integer
    var
        Result: Integer;
        NumAlign: Integer;
    begin
        Result := (16 * Version + 128) * Version + 64;
        if Version >= 2 then begin
            NumAlign := Version div 7 + 2;
            Result -= (25 * NumAlign - 10) * NumAlign - 55;
            if Version >= 7 then
                Result -= 36;
        end;
        exit(Result);
    end;

    local procedure NumDataCodewords(Version: Integer): Integer
    begin
        exit(NumRawModules(Version) div 8 - EccPerBlock(Version) * NumBlocks(Version));
    end;

    local procedure TextToUtf8(QRText: Text)
    var
        i: Integer;
        C: Integer;
        C2: Integer;
    begin
        TextByteCount := 0;
        i := 1;
        while i <= StrLen(QRText) do begin
            C := QRText[i];
            // UTF-16 surrogate pair -> code point
            if (C >= 55296) and (C <= 56319) and (i < StrLen(QRText)) then begin
                C2 := QRText[i + 1];
                if (C2 >= 56320) and (C2 <= 57343) then begin
                    C := 65536 + (C - 55296) * 1024 + (C2 - 56320);
                    i += 1;
                end;
            end;
            if C < 128 then
                AddTextByte(C)
            else
                if C < 2048 then begin
                    AddTextByte(192 + C div 64);
                    AddTextByte(128 + C mod 64);
                end else
                    if C < 65536 then begin
                        AddTextByte(224 + C div 4096);
                        AddTextByte(128 + (C div 64) mod 64);
                        AddTextByte(128 + C mod 64);
                    end else begin
                        AddTextByte(240 + C div 262144);
                        AddTextByte(128 + (C div 4096) mod 64);
                        AddTextByte(128 + (C div 64) mod 64);
                        AddTextByte(128 + C mod 64);
                    end;
            i += 1;
        end;
    end;

    local procedure AddTextByte(Value: Integer)
    begin
        if TextByteCount >= ArrayLen(TextBytes) then
            Error(ErrTextTooLong, TextByteCount);
        TextByteCount += 1;
        TextBytes[TextByteCount] := Value;
    end;

    local procedure AppendBits(Value: Integer; Length: Integer)
    var
        i: Integer;
    begin
        for i := Length - 1 downto 0 do begin
            BitCount += 1;
            if GetBit(Value, i) then
                BitBuffer[BitCount] := 1
            else
                BitBuffer[BitCount] := 0;
        end;
    end;

    // ============================================================ error correction

    local procedure ComputeDivisor(Degree: Integer)
    var
        i: Integer;
        j: Integer;
        Root: Integer;
    begin
        for j := 1 to Degree do
            Divisor[j] := 0;
        Divisor[Degree] := 1;
        Root := 1;
        for i := 1 to Degree do begin
            for j := 0 to Degree - 1 do begin
                Divisor[j + 1] := GfMul(Divisor[j + 1], Root);
                if j + 1 < Degree then
                    Divisor[j + 1] := XorBits(Divisor[j + 1], Divisor[j + 2], 8);
            end;
            Root := GfMul(Root, 2);
        end;
    end;

    local procedure ComputeRemainder(Start: Integer; Length: Integer; Degree: Integer; BlockNo: Integer)
    var
        i: Integer;
        k: Integer;
        Factor: Integer;
    begin
        for i := 1 to Degree do
            Remainder[i] := 0;
        for k := 0 to Length - 1 do begin
            Factor := XorBits(DataCodewords[Start + k + 1], Remainder[1], 8);
            for i := 1 to Degree - 1 do
                Remainder[i] := Remainder[i + 1];
            Remainder[Degree] := 0;
            for i := 1 to Degree do
                Remainder[i] := XorBits(Remainder[i], GfMul(Divisor[i], Factor), 8);
        end;
        for i := 1 to Degree do
            EccCodewords[BlockNo, i] := Remainder[i];
    end;

    local procedure AddEccAndInterleave()
    var
        NumBlk: Integer;
        EccLen: Integer;
        RawCodewords: Integer;
        NumShortBlocks: Integer;
        ShortDataLen: Integer;
        DataLen: Integer;
        Offset: Integer;
        i: Integer;
        j: Integer;
    begin
        NumBlk := NumBlocks(QRVersion);
        EccLen := EccPerBlock(QRVersion);
        RawCodewords := NumRawModules(QRVersion) div 8;
        NumShortBlocks := NumBlk - RawCodewords mod NumBlk;
        ShortDataLen := RawCodewords div NumBlk - EccLen;
        ComputeDivisor(EccLen);
        Offset := 0;
        for i := 0 to NumBlk - 1 do begin
            DataLen := ShortDataLen;
            if i >= NumShortBlocks then
                DataLen += 1;
            BlockOffset[i + 1] := Offset;
            BlockLength[i + 1] := DataLen;
            ComputeRemainder(Offset, DataLen, EccLen, i + 1);
            Offset += DataLen;
        end;
        // interleave data codewords, then ECC codewords
        CodewordCount := 0;
        for i := 0 to ShortDataLen do
            for j := 1 to NumBlk do
                if i < BlockLength[j] then begin
                    CodewordCount += 1;
                    AllCodewords[CodewordCount] := DataCodewords[BlockOffset[j] + i + 1];
                end;
        for i := 1 to EccLen do
            for j := 1 to NumBlk do begin
                CodewordCount += 1;
                AllCodewords[CodewordCount] := EccCodewords[j, i];
            end;
    end;

    // ============================================================ matrix

    local procedure SetFunction(X: Integer; Y: Integer; Dark: Boolean)
    begin
        Modules[Y + 1, X + 1] := Dark;
        IsFunction[Y + 1, X + 1] := true;
    end;

    local procedure DrawFunctionPatterns()
    var
        AlignPos: array[7] of Integer;
        NumAlign: Integer;
        i: Integer;
        j: Integer;
    begin
        // timing patterns
        for i := 0 to QRSize - 1 do begin
            SetFunction(6, i, i mod 2 = 0);
            SetFunction(i, 6, i mod 2 = 0);
        end;
        // finder patterns (with separators)
        DrawFinder(3, 3);
        DrawFinder(QRSize - 4, 3);
        DrawFinder(3, QRSize - 4);
        // alignment patterns
        NumAlign := GetAlignmentPositions(AlignPos);
        for i := 0 to NumAlign - 1 do
            for j := 0 to NumAlign - 1 do
                if not (((i = 0) and (j = 0)) or ((i = 0) and (j = NumAlign - 1)) or ((i = NumAlign - 1) and (j = 0))) then
                    DrawAlignment(AlignPos[i + 1], AlignPos[j + 1]);
        // reserve format and version areas
        DrawFormatBits(0);
        DrawVersion();
    end;

    local procedure DrawFinder(X: Integer; Y: Integer)
    var
        DX: Integer;
        DY: Integer;
        XX: Integer;
        YY: Integer;
        Dist: Integer;
    begin
        for DY := -4 to 4 do
            for DX := -4 to 4 do begin
                XX := X + DX;
                YY := Y + DY;
                if (XX >= 0) and (XX < QRSize) and (YY >= 0) and (YY < QRSize) then begin
                    Dist := MaxInt(Abs(DX), Abs(DY));
                    SetFunction(XX, YY, (Dist <> 2) and (Dist <> 4));
                end;
            end;
    end;

    local procedure DrawAlignment(X: Integer; Y: Integer)
    var
        DX: Integer;
        DY: Integer;
    begin
        for DY := -2 to 2 do
            for DX := -2 to 2 do
                SetFunction(X + DX, Y + DY, MaxInt(Abs(DX), Abs(DY)) <> 1);
    end;

    local procedure GetAlignmentPositions(var AlignPos: array[7] of Integer): Integer
    var
        NumAlign: Integer;
        Step: Integer;
        i: Integer;
    begin
        if QRVersion = 1 then
            exit(0);
        NumAlign := QRVersion div 7 + 2;
        Step := (QRVersion * 8 + NumAlign * 3 + 5) div (NumAlign * 4 - 4) * 2;
        AlignPos[1] := 6;
        for i := 1 to NumAlign - 1 do
            AlignPos[NumAlign - i + 1] := QRSize - 7 - (i - 1) * Step;
        exit(NumAlign);
    end;

    local procedure DrawFormatBits(Mask: Integer)
    var
        Data: Integer;
        Rem: Integer;
        Bits: Integer;
        i: Integer;
    begin
        // error correction level M = 00, followed by the 3 mask bits, BCH(15,5), XOR 0x5412
        Data := Mask;
        Rem := Data;
        for i := 1 to 10 do
            Rem := XorBits(Rem * 2, (Rem div 512) * 1335, 15); // 0x537
        Bits := XorBits(Data * 1024 + Rem, 21522, 15); // 0x5412
        // first copy
        for i := 0 to 5 do
            SetFunction(8, i, GetBit(Bits, i));
        SetFunction(8, 7, GetBit(Bits, 6));
        SetFunction(8, 8, GetBit(Bits, 7));
        SetFunction(7, 8, GetBit(Bits, 8));
        for i := 9 to 14 do
            SetFunction(14 - i, 8, GetBit(Bits, i));
        // second copy
        for i := 0 to 7 do
            SetFunction(QRSize - 1 - i, 8, GetBit(Bits, i));
        for i := 8 to 14 do
            SetFunction(8, QRSize - 15 + i, GetBit(Bits, i));
        SetFunction(8, QRSize - 8, true); // dark module
    end;

    local procedure DrawVersion()
    var
        Rem: Integer;
        Bits: Integer;
        A: Integer;
        B: Integer;
        Bit: Boolean;
        i: Integer;
    begin
        if QRVersion < 7 then
            exit;
        Rem := QRVersion;
        for i := 1 to 12 do
            Rem := XorBits(Rem * 2, (Rem div 2048) * 7973, 18); // 0x1F25
        Bits := QRVersion * 4096 + Rem;
        for i := 0 to 17 do begin
            Bit := GetBit(Bits, i);
            A := QRSize - 11 + i mod 3;
            B := i div 3;
            SetFunction(A, B, Bit);
            SetFunction(B, A, Bit);
        end;
    end;

    local procedure DrawCodewords()
    var
        i: Integer;
        j: Integer;
        Right: Integer;
        Vert: Integer;
        X: Integer;
        Y: Integer;
        Upward: Boolean;
    begin
        // zig-zag from the bottom-right corner, two columns at a time, skipping the vertical timing column
        i := 0;
        Right := QRSize - 1;
        while Right >= 1 do begin
            if Right = 6 then
                Right := 5;
            for Vert := 0 to QRSize - 1 do
                for j := 0 to 1 do begin
                    X := Right - j;
                    Upward := ((Right + 1) div 2) mod 2 = 0;
                    if Upward then
                        Y := QRSize - 1 - Vert
                    else
                        Y := Vert;
                    if (not IsFunction[Y + 1, X + 1]) and (i < CodewordCount * 8) then begin
                        Modules[Y + 1, X + 1] := GetBit(AllCodewords[(i div 8) + 1], 7 - i mod 8);
                        i += 1;
                    end;
                end;
            Right -= 2;
        end;
    end;

    local procedure MaskCondition(Mask: Integer; X: Integer; Y: Integer): Boolean
    begin
        case Mask of
            0:
                exit((X + Y) mod 2 = 0);
            1:
                exit(Y mod 2 = 0);
            2:
                exit(X mod 3 = 0);
            3:
                exit((X + Y) mod 3 = 0);
            4:
                exit((X div 3 + Y div 2) mod 2 = 0);
            5:
                exit((X * Y) mod 2 + (X * Y) mod 3 = 0);
            6:
                exit(((X * Y) mod 2 + (X * Y) mod 3) mod 2 = 0);
            else
                exit(((X + Y) mod 2 + (X * Y) mod 3) mod 2 = 0);
        end;
    end;

    local procedure ApplyMask(Mask: Integer)
    var
        X: Integer;
        Y: Integer;
    begin
        for Y := 0 to QRSize - 1 do
            for X := 0 to QRSize - 1 do
                if not IsFunction[Y + 1, X + 1] then
                    if MaskCondition(Mask, X, Y) then
                        Modules[Y + 1, X + 1] := not Modules[Y + 1, X + 1];
    end;

    local procedure GetLineModule(Horizontal: Boolean; Line: Integer; Pos: Integer): Boolean
    begin
        if Horizontal then
            exit(Modules[Line + 1, Pos + 1]);
        exit(Modules[Pos + 1, Line + 1]);
    end;

    local procedure GetPenalty(): Integer
    var
        Penalty: Integer;
        Dir: Integer;
        Horizontal: Boolean;
        Line: Integer;
        Pos: Integer;
        RunLength: Integer;
        k: Integer;
        Match1: Boolean;
        Match2: Boolean;
        ModuleChar: Char;
        X: Integer;
        Y: Integer;
        Dark: Integer;
        Total: Integer;
        C: Boolean;
        Pattern1: Text;
        Pattern2: Text;
    begin
        Pattern1 := Pattern1Txt;
        Pattern2 := Pattern2Txt;
        Penalty := 0;
        for Dir := 0 to 1 do begin
            Horizontal := Dir = 0;
            for Line := 0 to QRSize - 1 do begin
                // N1: runs of 5 or more same-colour modules
                RunLength := 1;
                for Pos := 1 to QRSize - 1 do
                    if GetLineModule(Horizontal, Line, Pos) = GetLineModule(Horizontal, Line, Pos - 1) then
                        RunLength += 1
                    else begin
                        if RunLength >= 5 then
                            Penalty += RunLength - 2;
                        RunLength := 1;
                    end;
                if RunLength >= 5 then
                    Penalty += RunLength - 2;
                // N3: finder-like patterns 1011101 with 4 light modules on either side
                for Pos := 0 to QRSize - 11 do begin
                    Match1 := true;
                    Match2 := true;
                    for k := 0 to 10 do begin
                        if GetLineModule(Horizontal, Line, Pos + k) then
                            ModuleChar := '1'
                        else
                            ModuleChar := '0';
                        if ModuleChar <> Pattern1[k + 1] then
                            Match1 := false;
                        if ModuleChar <> Pattern2[k + 1] then
                            Match2 := false;
                    end;
                    if Match1 then
                        Penalty += 40;
                    if Match2 then
                        Penalty += 40;
                end;
            end;
        end;
        // N2: 2x2 blocks of the same colour
        for Y := 0 to QRSize - 2 do
            for X := 0 to QRSize - 2 do begin
                C := Modules[Y + 1, X + 1];
                if (C = Modules[Y + 1, X + 2]) and (C = Modules[Y + 2, X + 1]) and (C = Modules[Y + 2, X + 2]) then
                    Penalty += 3;
            end;
        // N4: balance of dark and light modules
        Dark := 0;
        for Y := 0 to QRSize - 1 do
            for X := 0 to QRSize - 1 do
                if Modules[Y + 1, X + 1] then
                    Dark += 1;
        Total := QRSize * QRSize;
        k := (Abs(Dark * 20 - Total * 10) + Total - 1) div Total - 1;
        Penalty += k * 10;
        exit(Penalty);
    end;

    // ============================================================ BMP output

    local procedure WriteBmp(var BmpOutStream: OutStream; Scale: Integer; QuietZone: Integer)
    var
        Dim: Integer;
        RowBytes: Integer;
        ImageSize: Integer;
        Row: Integer;
        Col: Integer;
        X: Integer;
        Y: Integer;
        ByteValue: Integer;
        NumBits: Integer;
        Written: Integer;
        k: Integer;
        Dark: Boolean;
    begin
        if Scale < 1 then
            Scale := 4;
        Dim := (QRSize + 2 * QuietZone) * Scale;
        RowBytes := ((Dim + 31) div 32) * 4;
        ImageSize := RowBytes * Dim;
        // BITMAPFILEHEADER (14 bytes)
        WriteByte(BmpOutStream, 66); // 'B'
        WriteByte(BmpOutStream, 77); // 'M'
        WriteLE(BmpOutStream, 62 + ImageSize, 4);
        WriteLE(BmpOutStream, 0, 4);
        WriteLE(BmpOutStream, 62, 4); // pixel data offset = 14 + 40 + 8
        // BITMAPINFOHEADER (40 bytes)
        WriteLE(BmpOutStream, 40, 4);
        WriteLE(BmpOutStream, Dim, 4); // width
        WriteLE(BmpOutStream, Dim, 4); // height (positive = bottom-up)
        WriteLE(BmpOutStream, 1, 2); // planes
        WriteLE(BmpOutStream, 1, 2); // 1 bit per pixel
        WriteLE(BmpOutStream, 0, 4); // no compression
        WriteLE(BmpOutStream, ImageSize, 4);
        WriteLE(BmpOutStream, 2835, 4); // 72 dpi
        WriteLE(BmpOutStream, 2835, 4);
        WriteLE(BmpOutStream, 2, 4); // colours used
        WriteLE(BmpOutStream, 2, 4);
        // palette: 0 = black, 1 = white (B, G, R, reserved)
        WriteLE(BmpOutStream, 0, 4);
        WriteByte(BmpOutStream, 255);
        WriteByte(BmpOutStream, 255);
        WriteByte(BmpOutStream, 255);
        WriteByte(BmpOutStream, 0);
        // pixel rows, bottom-up, each padded to 4 bytes
        for Row := Dim - 1 downto 0 do begin
            Y := Row div Scale - QuietZone;
            ByteValue := 0;
            NumBits := 0;
            Written := 0;
            for Col := 0 to Dim - 1 do begin
                X := Col div Scale - QuietZone;
                Dark := false;
                if (X >= 0) and (X < QRSize) and (Y >= 0) and (Y < QRSize) then
                    Dark := Modules[Y + 1, X + 1];
                ByteValue := ByteValue * 2;
                if not Dark then
                    ByteValue += 1;
                NumBits += 1;
                if NumBits = 8 then begin
                    WriteByte(BmpOutStream, ByteValue);
                    Written += 1;
                    ByteValue := 0;
                    NumBits := 0;
                end;
            end;
            if NumBits > 0 then begin
                for k := NumBits + 1 to 8 do
                    ByteValue := ByteValue * 2 + 1;
                WriteByte(BmpOutStream, ByteValue);
                Written += 1;
            end;
            for k := Written + 1 to RowBytes do
                WriteByte(BmpOutStream, 0);
        end;
    end;

    local procedure WriteByte(var BmpOutStream: OutStream; Value: Integer)
    var
        B: Byte;
    begin
        B := Value;
        BmpOutStream.Write(B);
    end;

    local procedure WriteLE(var BmpOutStream: OutStream; Value: Integer; NumBytes: Integer)
    var
        i: Integer;
    begin
        for i := 1 to NumBytes do begin
            WriteByte(BmpOutStream, Value mod 256);
            Value := Value div 256;
        end;
    end;
}
