using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Web.Script.Serialization;

// fake-tray <fixtures> <tsync-panel> <panel arguments...>: runs the popup with
// its pipe answered from linux-panel's fixtures, state.json for state and
// <domain>-<action>.json for an ask (null when there is none), and exits with
// the popup's status.
static class FakeTray
{
    static int Main(string[] args)
    {
        if (args.Length < 2)
        {
            Console.Error.WriteLine("usage: fake-tray <fixtures> <tsync-panel> [arguments]");
            return 2;
        }
        var fixtures = args[0];
        var start = new ProcessStartInfo(args[1], string.Join(" ", Quoted(args, 2)))
        {
            UseShellExecute = false,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            StandardOutputEncoding = new UTF8Encoding(false),
        };
        var json = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
        using var panel = Process.Start(start);
        var input = new StreamWriter(panel.StandardInput.BaseStream, new UTF8Encoding(false)) { AutoFlush = true, NewLine = "\n" };
        var asked = 0;
        string line;
        while ((line = panel.StandardOutput.ReadLine()) != null)
        {
            var request = json.DeserializeObject(line) as Dictionary<string, object>;
            if (request == null || !request.TryGetValue("id", out var id)) continue;
            object reply;
            if (request.ContainsKey("state")) reply = Fixture(json, fixtures, "state.json");
            else if (request.TryGetValue("ask", out var ask) && ask is Dictionary<string, object> a)
            {
                asked++;
                var action = (a["request"] as Dictionary<string, object>)?["action"] as string;
                reply = Fixture(json, fixtures, $"{a["domain"]}-{action}.json");
            }
            else reply = "";
            input.WriteLine(json.Serialize(new Dictionary<string, object> { ["id"] = id, ["reply"] = reply }));
        }
        panel.WaitForExit();
        Console.WriteLine($"{asked} requests asked");
        return asked == 0 ? 1 : panel.ExitCode;
    }

    static object Fixture(JavaScriptSerializer json, string dir, string name)
    {
        var path = Path.Combine(dir, name);
        return File.Exists(path) ? json.DeserializeObject(File.ReadAllText(path)) : null;
    }

    static IEnumerable<string> Quoted(string[] args, int from)
    {
        for (var i = from; i < args.Length; i++) yield return "\"" + args[i] + "\"";
    }
}
