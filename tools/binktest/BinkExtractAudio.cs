// SPDX-License-Identifier: CC-BY-NC-4.0
using Microsoft.Win32.SafeHandles;
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

public static class BinkExtractAudio
{
    private const string BinkDll = "bink2w64.dll";
    private const uint BinkFileHandle = 0x00800000;
    private const int WaveHeaderSize = 44;

    [StructLayout(LayoutKind.Explicit)]
    private struct BinkStatus
    {
        [FieldOffset(0x08)] public int FrameCount;
        [FieldOffset(0x0c)] public int FrameNumber;
        [FieldOffset(0x1c)] public int ReadError;
    }

    // Prefix of the BINKTRACK descriptor returned by the game's Bink 2 decoder.
    [StructLayout(LayoutKind.Sequential)]
    private struct TrackFormat
    {
        public int SampleRate;
        public int Channels;
        public int BufferSize;
    }

    [DllImport(BinkDll, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr BinkOpen(SafeFileHandle file, uint flags);
    [DllImport(BinkDll, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr BinkGetError();
    [DllImport(BinkDll, CallingConvention = CallingConvention.Cdecl)]
    private static extern void BinkClose(IntPtr movie);
    [DllImport(BinkDll, CallingConvention = CallingConvention.Cdecl)]
    private static extern void BinkNextFrame(IntPtr movie);
    [DllImport(BinkDll, CallingConvention = CallingConvention.Cdecl)]
    private static extern void BinkSetSoundOnOff(IntPtr movie, int enabled);
    [DllImport(BinkDll, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr BinkOpenTrack(IntPtr movie, uint trackIndex);
    [DllImport(BinkDll, CallingConvention = CallingConvention.Cdecl)]
    private static extern void BinkCloseTrack(IntPtr track);
    [DllImport(BinkDll, CallingConvention = CallingConvention.Cdecl)]
    private static extern uint BinkGetTrackData(IntPtr track, IntPtr buffer, uint capacity);

    public static int Main(string[] args)
    {
        if (args.Length != 2)
        {
            Console.Error.WriteLine("Usage: BinkExtractAudio <bk2file> <out.wav>");
            return 2;
        }

        try
        {
            string input = Path.GetFullPath(args[0]);
            string output = Path.GetFullPath(args[1]);
            if (string.Equals(input, output, StringComparison.OrdinalIgnoreCase))
                throw new IOException("Input and output must be different files");

            string pending = Path.Combine(Path.GetDirectoryName(output), ".bink-audio-" + Guid.NewGuid().ToString("N") + ".tmp");
            try
            {
                using (var file = new FileStream(input, FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    Extract(file, pending);
                }

                if (File.Exists(output))
                    File.Replace(pending, output, null);
                else
                    File.Move(pending, output);
            }
            finally
            {
                if (File.Exists(pending))
                    File.Delete(pending);
            }

            Console.WriteLine("WAV written: " + output);
            Console.WriteLine("DONE");
            return 0;
        }
        catch (DllNotFoundException)
        {
            Console.Error.WriteLine("Could not load bink2w64.dll from the Helldivers 2 installation");
            return 1;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine(ex.Message);
            return 1;
        }
    }

    private static void Extract(FileStream file, string pending)
    {
        if (file.Length < 44)
            throw new InvalidDataException("File is shorter than the Bink header");

        uint frames;
        using (var reader = new BinaryReader(file, Encoding.ASCII, true))
        {
            file.Position = 4;
            long declaredSize = reader.ReadUInt32() + 8L;
            frames = reader.ReadUInt32();
            if (declaredSize != file.Length)
                throw new InvalidDataException("Bink header file size does not match the input length");
            if (frames == 0 || frames > 1000000)
                throw new InvalidDataException("Invalid Bink frame count");
        }

        file.Position = 0;
        IntPtr movie = BinkOpen(file.SafeFileHandle, BinkFileHandle);
        if (movie == IntPtr.Zero)
            throw new InvalidDataException("BinkOpen failed. " + Marshal.PtrToStringAnsi(BinkGetError()));

        try
        {
            BinkSetSoundOnOff(movie, 0);
            IntPtr track = BinkOpenTrack(movie, 0);
            if (track == IntPtr.Zero)
                throw new InvalidDataException("Bink audio track 0 could not be opened. " + Marshal.PtrToStringAnsi(BinkGetError()));

            try
            {
                WriteWave(movie, track, (int)frames, pending);
            }
            finally
            {
                BinkCloseTrack(track);
            }
        }
        finally
        {
            BinkClose(movie);
        }
    }

    private static void WriteWave(IntPtr movie, IntPtr track, int frames, string pending)
    {
        TrackFormat format = Marshal.PtrToStructure<TrackFormat>(track);
        if (format.SampleRate <= 0 || format.SampleRate > 65535 || (format.Channels != 1 && format.Channels != 2) ||
            format.BufferSize <= 0 || format.BufferSize > 64 * 1024 * 1024)
            throw new InvalidDataException("Invalid Bink audio track format");

        int alignment = format.Channels * sizeof(short);
        var buffer = new byte[format.BufferSize];
        IntPtr nativeBuffer = Marshal.AllocHGlobal(buffer.Length);
        try
        {
            using (var writer = new BinaryWriter(new FileStream(pending, FileMode.CreateNew, FileAccess.Write, FileShare.None)))
            {
                writer.BaseStream.Position = WaveHeaderSize;
                long dataSize = 0;
                for (int frame = 1; frame <= frames; frame++)
                {
                    if (frame > 1)
                        BinkNextFrame(movie);

                    uint count = BinkGetTrackData(track, nativeBuffer, (uint)buffer.Length);
                    var status = Marshal.PtrToStructure<BinkStatus>(movie);
                    string error = Marshal.PtrToStringAnsi(BinkGetError());
                    if (status.ReadError != 0 || status.FrameCount != frames || status.FrameNumber != frame || !string.IsNullOrEmpty(error))
                        throw new InvalidDataException("Bink audio read failed at frame " + frame + ". " + error);
                    if (count > buffer.Length || count % alignment != 0)
                        throw new InvalidDataException("Invalid PCM packet at frame " + frame);
                    if (count == 0)
                        continue;

                    dataSize += count;
                    if (dataSize > uint.MaxValue - 36L)
                        throw new InvalidDataException("Decoded audio exceeds the WAV size limit");

                    Marshal.Copy(nativeBuffer, buffer, 0, (int)count);
                    writer.Write(buffer, 0, (int)count);
                }

                if (dataSize == 0)
                    throw new InvalidDataException("Bink audio track 0 contained no PCM data");

                writer.BaseStream.Position = 0;
                writer.Write(Encoding.ASCII.GetBytes("RIFF"));
                writer.Write((uint)(36 + dataSize));
                writer.Write(Encoding.ASCII.GetBytes("WAVEfmt "));
                writer.Write(16);
                writer.Write((ushort)1);
                writer.Write((ushort)format.Channels);
                writer.Write(format.SampleRate);
                writer.Write(format.SampleRate * alignment);
                writer.Write((ushort)alignment);
                writer.Write((ushort)16);
                writer.Write(Encoding.ASCII.GetBytes("data"));
                writer.Write((uint)dataSize);
            }
        }
        finally
        {
            Marshal.FreeHGlobal(nativeBuffer);
        }
    }
}
