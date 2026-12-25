// SPDX-License-Identifier: CC-BY-NC-4.0
using Microsoft.Win32.SafeHandles;
using System;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

public static class BinkTest
{
    private const string BinkDll = "bink2w64.dll";
    private const uint BinkFileHandle = 0x00800000;
    private const int HeaderSize = 0x2c;

    // These fields are in the public BINK structure at the start of the native handle.
    [StructLayout(LayoutKind.Explicit)]
    private struct BinkStatus
    {
        [FieldOffset(0x08)] public int FrameCount;
        [FieldOffset(0x0c)] public int FrameNumber;
        [FieldOffset(0x10)] public int LastFrameNumber;
        [FieldOffset(0x1c)] public int ReadError;
    }

    [DllImport(BinkDll, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr BinkOpen(SafeFileHandle file, uint flags);
    [DllImport(BinkDll, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr BinkGetError();
    [DllImport(BinkDll, CallingConvention = CallingConvention.Cdecl)]
    private static extern void BinkClose(IntPtr movie);
    [DllImport(BinkDll, CallingConvention = CallingConvention.Cdecl)]
    private static extern void BinkDoFrame(IntPtr movie);
    [DllImport(BinkDll, CallingConvention = CallingConvention.Cdecl)]
    private static extern void BinkNextFrame(IntPtr movie);
    [DllImport(BinkDll, CallingConvention = CallingConvention.Cdecl)]
    private static extern void BinkSetSoundOnOff(IntPtr movie, int enabled);

    public static int Main(string[] args)
    {
        int limit = int.MaxValue;
        if (args.Length < 1 || args.Length > 2 || (args.Length == 2 &&
            (!int.TryParse(args[1], NumberStyles.None, CultureInfo.InvariantCulture, out limit) || limit <= 0)))
        {
            Console.Error.WriteLine("Usage: binktest <file> [positive frame limit]");
            return 2;
        }

        try
        {
            int total;
            int frames;
            using (var file = new FileStream(args[0], FileMode.Open, FileAccess.Read, FileShare.Read))
            {
                total = ValidateContainer(file);
                frames = Math.Min(limit, total);
                Console.WriteLine("Decoding {0} of {1} frames in {2}", frames, total, args[0]);
                DecodeFrames(file, frames, total);
            }

            Console.WriteLine(string.Format(CultureInfo.InvariantCulture,
                "HD2_DECODE_OK frames={0} total={1}", frames, total));
            return 0;
        }
        catch (DllNotFoundException)
        {
            Console.Error.WriteLine("HD2_DECODE_ERROR could not load bink2w64.dll from the Helldivers 2 installation");
            return 1;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine("HD2_DECODE_ERROR " + ex.Message);
            return 1;
        }
    }

    private static int ValidateContainer(FileStream file)
    {
        if (file.Length < HeaderSize)
            throw new InvalidDataException("File is shorter than the Bink header");

        using (var reader = new BinaryReader(file, Encoding.ASCII, true))
        {
            string magic = Encoding.ASCII.GetString(reader.ReadBytes(4));
            bool bink2 = magic.StartsWith("KB2", StringComparison.Ordinal);
            if ((!bink2 && !magic.StartsWith("BIK", StringComparison.Ordinal)) || magic[3] < 'a' || magic[3] > 'z')
                throw new InvalidDataException("Invalid Bink signature");

            long declaredSize = reader.ReadUInt32() + 8L;
            uint frameCount = reader.ReadUInt32();
            uint largestFrame = reader.ReadUInt32();
            uint indexCapacity = reader.ReadUInt32();
            uint width = reader.ReadUInt32();
            uint height = reader.ReadUInt32();
            uint frameRate = reader.ReadUInt32();
            uint frameRateDivisor = reader.ReadUInt32();
            uint flags = reader.ReadUInt32();
            uint tracks = reader.ReadUInt32();

            if (declaredSize != file.Length)
                throw new InvalidDataException("Bink header file size does not match the input length");
            if (frameCount == 0 || frameCount > indexCapacity || indexCapacity > 1000000)
                throw new InvalidDataException("Invalid Bink frame count");
            if (width == 0 || height == 0 || width > 32767 || height > 32767 || frameRate == 0 || frameRateDivisor == 0)
                throw new InvalidDataException("Invalid Bink dimensions or frame rate");
            if (tracks > 256)
                throw new InvalidDataException("Invalid Bink audio track count");

            long indexStart = HeaderSize + tracks * 12L;
            if (bink2)
            {
                // Bink 2 puts extra header words before its track descriptors and frame index.
                indexStart += 4L * (1 + (flags >> 24));
                if ((flags & 0x4) != 0)
                    indexStart += 12;
                else if ((flags & 0x10000) != 0)
                    indexStart += 24;
            }

            long indexEnd = indexStart + 4L * (indexCapacity + 1);
            if (indexEnd >= declaredSize || largestFrame == 0 || largestFrame > declaredSize - indexEnd)
                throw new InvalidDataException("Bink frame index or maximum frame size exceeds the file bounds");

            file.Position = indexStart;
            // The low bits of frame offsets carry flags. The last entry marks the end of the data.
            uint offset = reader.ReadUInt32() & ~3u;
            if (offset < indexEnd)
                throw new InvalidDataException("First Bink frame overlaps the header or frame index");

            for (int frame = 1; frame <= frameCount; frame++)
            {
                uint next = reader.ReadUInt32() & ~3u;
                if (next <= offset || next > declaredSize || next - offset > largestFrame)
                    throw new InvalidDataException("Invalid Bink frame index entry for frame " + frame);
                offset = next;
            }
            if (offset != declaredSize)
                throw new InvalidDataException("Last Bink frame does not end at the declared file size");

            return (int)frameCount;
        }
    }

    private static void DecodeFrames(FileStream file, int frames, int total)
    {
        // Open the same file by handle, so native ANSI filename conversion is unnecessary.
        // BINKFILEHANDLE leaves ownership with the FileStream, which outlives the decoder.
        file.Position = 0;
        IntPtr movie = BinkOpen(file.SafeFileHandle, BinkFileHandle);
        if (movie == IntPtr.Zero)
            throw new InvalidDataException("BinkOpen failed. " + Marshal.PtrToStringAnsi(BinkGetError()));

        try
        {
            BinkSetSoundOnOff(movie, 0);
            for (int frame = 1; frame <= frames; frame++)
            {
                if (frame > 1)
                    BinkNextFrame(movie);

                CheckDecoderFrame(movie, frame, total, false);
                BinkDoFrame(movie);
                CheckDecoderFrame(movie, frame, total, true);

                if (frame % 500 == 0 && frame < frames)
                    Console.WriteLine("Decoded {0} of {1} frames", frame, frames);
            }
        }
        finally
        {
            BinkClose(movie);
        }
    }

    private static void CheckDecoderFrame(IntPtr movie, int frame, int total, bool decoded)
    {
        var status = Marshal.PtrToStructure<BinkStatus>(movie);
        string error = Marshal.PtrToStringAnsi(BinkGetError());
        if (status.ReadError != 0 || !string.IsNullOrEmpty(error))
        {
            if (string.IsNullOrEmpty(error))
                error = "Decoder reported a read error";
            throw new InvalidDataException("Frame " + frame + ". " + error);
        }

        if (status.FrameCount != total || status.FrameNumber != frame || (decoded && status.LastFrameNumber != frame))
            throw new InvalidDataException("Decoder did not reach or complete the expected frame " + frame);
    }
}
