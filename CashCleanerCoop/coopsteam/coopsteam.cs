// coopsteam: the co-op mod's helper for Steam invitations. The game's Lua cannot call Steamworks, so this program does
// it beside the game, as the same Steam user and app (steam_appid.txt next to the game's executable). The game's own
// Steam lobby (made by the mod through the engine's session node) holds the host's address: P2PADDR and P2PPORT.
//   coopsteam               -> waits beside the game until it closes (the mod starts it), talking through files here:
//                              request.txt "lobby <id>"  ->  answer.txt "<id> steam.<host>:<port>" or "<id> error ..."
//                              join.txt "steam.<host>:<port>" when Steam asks the running game to join a friend
//   coopsteam dump          -> this app's lobbies with their owner and data (diagnostics), to stdout
//   coopsteam lobby <id>    -> the address of the host of lobby <id>, to stdout
// Built with the C# compiler of .NET Framework 4, which every Windows has (see build.ps1).
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

static class Api
{
    const string Dll = "steam_api64.dll";
    [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)] public static extern IntPtr LoadLibrary(string path);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_Init();
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] public static extern void SteamAPI_Shutdown();
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] public static extern int SteamAPI_GetHSteamPipe();
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] public static extern void SteamAPI_ManualDispatch_Init();
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] public static extern void SteamAPI_ManualDispatch_RunFrame(int pipe);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ManualDispatch_GetNextCallback(int pipe, out CallbackMsg msg);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] public static extern void SteamAPI_ManualDispatch_FreeLastCallback(int pipe);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ManualDispatch_GetAPICallResult(int pipe, ulong call, byte[] result, int size, int expected, [MarshalAs(UnmanagedType.I1)] out bool failed);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] public static extern IntPtr SteamAPI_SteamMatchmaking_v009();
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] public static extern void SteamAPI_ISteamMatchmaking_AddRequestLobbyListDistanceFilter(IntPtr mm, int filter);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] public static extern ulong SteamAPI_ISteamMatchmaking_RequestLobbyList(IntPtr mm);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] public static extern ulong SteamAPI_ISteamMatchmaking_GetLobbyByIndex(IntPtr mm, int index);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamMatchmaking_RequestLobbyData(IntPtr mm, ulong lobby);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] public static extern IntPtr SteamAPI_ISteamMatchmaking_GetLobbyData(IntPtr mm, ulong lobby, byte[] key);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] public static extern int SteamAPI_ISteamMatchmaking_GetLobbyDataCount(IntPtr mm, ulong lobby);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] public static extern bool SteamAPI_ISteamMatchmaking_GetLobbyDataByIndex(IntPtr mm, ulong lobby, int index, byte[] key, int keySize, byte[] value, int valueSize);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] public static extern ulong SteamAPI_ISteamMatchmaking_GetLobbyOwner(IntPtr mm, ulong lobby);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] public static extern int SteamAPI_ISteamMatchmaking_GetNumLobbyMembers(IntPtr mm, ulong lobby);
}

[StructLayout(LayoutKind.Sequential, Pack = 8)]
struct CallbackMsg
{
    public int User;
    public int Callback;
    public IntPtr Param;
    public int ParamSize;
}

static class Program
{
    const string GameProcess = "CashCleanerSim-Win64-Shipping";
    const int ApiCallCompleted = 703;    // SteamAPICallCompleted_t
    const int LobbyMatchList = 510;      // LobbyMatchList_t
    const int LobbyDataUpdate = 505;     // LobbyDataUpdate_t: lobby, member, success
    const int LobbyJoinRequested = 333;  // GameLobbyJoinRequested_t: lobby, friend
    const int PresenceJoinRequested = 337; // GameRichPresenceJoinRequested_t: friend, connect[256]

    static int pipe;
    static IntPtr mm;
    static string here;
    static readonly HashSet<ulong> updated = new HashSet<ulong>(); // lobbies whose data arrived
    static readonly Queue<ulong> joinLobbies = new Queue<ulong>();  // lobbies Steam asked to join

    static int Main(string[] args)
    {
        here = Path.GetDirectoryName(typeof(Program).Assembly.Location);
        string game = FindGame();
        if (game == null) { Log("no steam_appid.txt above " + here); return 2; }
        string appId = File.ReadAllText(Path.Combine(game, "steam_appid.txt")).Trim();
        Environment.SetEnvironmentVariable("SteamAppId", appId);
        Environment.SetEnvironmentVariable("SteamGameId", appId);
        Directory.SetCurrentDirectory(game);
        string dll = Path.GetFullPath(Path.Combine(game, @"..\..\..\Engine\Binaries\ThirdParty\Steamworks\Steamv157\Win64\steam_api64.dll"));
        if (Api.LoadLibrary(dll) == IntPtr.Zero) { Log("cannot load " + dll); return 2; }
        string command = args.Length > 0 ? args[0] : "";
        bool created;
        using (var single = new Mutex(true, @"Local\CashCleanerCoopSteam", out created))
        {
            if (command == "" && !created) return 0; // already waiting beside this game
            if (!Api.SteamAPI_Init()) { Log("Steam is not running for this user"); return 3; }
            try
            {
                pipe = Api.SteamAPI_GetHSteamPipe();
                Api.SteamAPI_ManualDispatch_Init();
                mm = Api.SteamAPI_SteamMatchmaking_v009();
                if (command == "") return Serve(game);
                if (command == "dump") return Dump();
                if (command == "lobby" && args.Length > 1) { Console.WriteLine(Resolve(ulong.Parse(args[1]))); return 0; }
                Console.WriteLine("usage: coopsteam [dump | lobby <id>]");
                return 1;
            }
            finally
            {
                Api.SteamAPI_Shutdown();
            }
        }
    }

    // The game's Binaries\Win64 (where steam_appid.txt is): up from this program's folder.
    static string FindGame()
    {
        for (string dir = here; dir != null; dir = Path.GetDirectoryName(dir))
        {
            if (File.Exists(Path.Combine(dir, "steam_appid.txt"))) return dir;
        }
        return null;
    }

    static void Log(string line)
    {
        try { File.AppendAllText(Path.Combine(here, "coopsteam.log"), DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss ") + line + "\r\n"); }
        catch (IOException) { }
        Console.WriteLine(line);
    }

    static void WriteAtomic(string name, string text)
    {
        string path = Path.Combine(here, name);
        File.WriteAllText(path + ".tmp", text);
        if (File.Exists(path)) File.Delete(path);
        File.Move(path + ".tmp", path);
    }

    // Steam's callbacks since the last call: lobby data and join requests are noted, the rest let go.
    static void Pump()
    {
        Api.SteamAPI_ManualDispatch_RunFrame(pipe);
        CallbackMsg msg;
        while (Api.SteamAPI_ManualDispatch_GetNextCallback(pipe, out msg))
        {
            try
            {
                if (msg.Callback == LobbyDataUpdate) updated.Add((ulong)Marshal.ReadInt64(msg.Param));
                else if (msg.Callback == LobbyJoinRequested) joinLobbies.Enqueue((ulong)Marshal.ReadInt64(msg.Param));
                else if (msg.Callback == PresenceJoinRequested)
                {
                    string connect = Marshal.PtrToStringAnsi(msg.Param + 8);
                    Log("join requested by presence: " + connect);
                    int at = connect.IndexOf("+connect_lobby", StringComparison.Ordinal);
                    ulong lobby;
                    if (at >= 0 && ulong.TryParse(connect.Substring(at + 14).Trim().Split(' ')[0], out lobby)) joinLobbies.Enqueue(lobby);
                }
            }
            finally
            {
                Api.SteamAPI_ManualDispatch_FreeLastCallback(pipe);
            }
        }
    }

    static string Data(ulong lobby, string key)
    {
        IntPtr p = Api.SteamAPI_ISteamMatchmaking_GetLobbyData(mm, lobby, Encoding.UTF8.GetBytes(key + "\0"));
        return p == IntPtr.Zero ? "" : Marshal.PtrToStringAnsi(p);
    }

    // "steam.<host>:<port>" from the lobby's data (the engine's Steam sessions write the host's P2P address there).
    static string Resolve(ulong lobby)
    {
        updated.Remove(lobby);
        if (!Api.SteamAPI_ISteamMatchmaking_RequestLobbyData(mm, lobby)) return "error: no such lobby";
        DateTime until = DateTime.UtcNow.AddSeconds(10);
        while (!updated.Contains(lobby) && DateTime.UtcNow < until)
        {
            Pump();
            Thread.Sleep(20);
        }
        string host = Data(lobby, "P2PADDR");
        if (host == "") host = Data(lobby, "OWNINGID");
        if (host == "") return updated.Contains(lobby) ? "error: the lobby has no host address" : "error: no answer from Steam";
        string port = Data(lobby, "P2PPORT");
        return "steam." + host + ":" + (port == "" ? "7777" : port);
    }

    static bool GameRunning(string game)
    {
        foreach (var p in Process.GetProcessesByName(GameProcess))
        {
            try
            {
                if (Path.GetDirectoryName(p.MainModule.FileName).Equals(game, StringComparison.OrdinalIgnoreCase)) return true;
            }
            catch (Exception) { } // a copy in another Windows session
            finally { p.Dispose(); }
        }
        return false;
    }

    static int Serve(string game)
    {
        Log("waiting beside " + game);
        DateTime nextCheck = DateTime.UtcNow.AddSeconds(30); // the game may still be starting
        string request = Path.Combine(here, "request.txt");
        while (true)
        {
            Pump();
            while (joinLobbies.Count > 0)
            {
                ulong lobby = joinLobbies.Dequeue();
                string address = Resolve(lobby);
                Log("invitation to lobby " + lobby + ": " + address);
                if (address.StartsWith("steam.")) WriteAtomic("join.txt", address);
            }
            if (File.Exists(request))
            {
                string text = File.ReadAllText(request).Trim();
                File.Delete(request);
                string[] parts = text.Split(' ');
                ulong lobby;
                if (parts.Length == 2 && parts[0] == "lobby" && ulong.TryParse(parts[1], out lobby))
                {
                    string answer = Resolve(lobby);
                    Log("lobby " + lobby + ": " + answer);
                    WriteAtomic("answer.txt", lobby + " " + answer);
                }
            }
            if (DateTime.UtcNow > nextCheck)
            {
                if (!GameRunning(game)) { Log("the game is gone"); return 0; }
                nextCheck = DateTime.UtcNow.AddSeconds(1);
            }
            Thread.Sleep(100);
        }
    }

    static int Dump()
    {
        Api.SteamAPI_ISteamMatchmaking_AddRequestLobbyListDistanceFilter(mm, 3); // worldwide
        ulong call = Api.SteamAPI_ISteamMatchmaking_RequestLobbyList(mm);
        int found = -1;
        DateTime until = DateTime.UtcNow.AddSeconds(10);
        while (found < 0 && DateTime.UtcNow < until)
        {
            Api.SteamAPI_ManualDispatch_RunFrame(pipe);
            CallbackMsg msg;
            while (Api.SteamAPI_ManualDispatch_GetNextCallback(pipe, out msg))
            {
                if (msg.Callback == ApiCallCompleted && (ulong)Marshal.ReadInt64(msg.Param) == call)
                {
                    var result = new byte[4];
                    bool failed;
                    if (Api.SteamAPI_ManualDispatch_GetAPICallResult(pipe, call, result, result.Length, LobbyMatchList, out failed) && !failed)
                        found = BitConverter.ToInt32(result, 0);
                }
                Api.SteamAPI_ManualDispatch_FreeLastCallback(pipe);
            }
            Thread.Sleep(20);
        }
        Console.WriteLine("lobbies: {0}", found);
        for (int i = 0; i < found; i++)
        {
            ulong lobby = Api.SteamAPI_ISteamMatchmaking_GetLobbyByIndex(mm, i);
            Console.WriteLine("lobby {0}: owner {1}, members {2}, address {3}", lobby, Api.SteamAPI_ISteamMatchmaking_GetLobbyOwner(mm, lobby),
                Api.SteamAPI_ISteamMatchmaking_GetNumLobbyMembers(mm, lobby), Resolve(lobby));
            int count = Api.SteamAPI_ISteamMatchmaking_GetLobbyDataCount(mm, lobby);
            for (int k = 0; k < count; k++)
            {
                var key = new byte[256];
                var value = new byte[8192];
                if (Api.SteamAPI_ISteamMatchmaking_GetLobbyDataByIndex(mm, lobby, k, key, key.Length, value, value.Length))
                    Console.WriteLine("  {0} = {1}", Cut(key), Cut(value));
            }
        }
        return found >= 0 ? 0 : 4;
    }

    static string Cut(byte[] buffer)
    {
        int n = Array.IndexOf(buffer, (byte)0);
        return Encoding.UTF8.GetString(buffer, 0, n < 0 ? buffer.Length : n);
    }
}
