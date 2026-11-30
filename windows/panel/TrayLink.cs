using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Threading;
using System.Windows.Threading;

namespace Tsync.Panel
{
    /// windows-panel §1: the tray at the other end of standard input and
    /// output. Requests are answered by id, and every callback and [Toggled]
    /// runs on the interface thread.
    sealed class TrayLink
    {
        readonly TextWriter output;
        readonly TextReader input;
        readonly Dispatcher dispatcher;
        readonly Dictionary<int, Action<object, string>> waiting = new Dictionary<int, Action<object, string>>();
        int next;

        public event Action Toggled;
        public event Action Gone;

        public TrayLink(Dispatcher dispatcher)
        {
            this.dispatcher = dispatcher;
            var utf8 = new UTF8Encoding(false);
            input = new StreamReader(Console.OpenStandardInput(), utf8);
            output = new StreamWriter(Console.OpenStandardOutput(), utf8) { AutoFlush = true, NewLine = "\n" };
            new Thread(Read) { IsBackground = true, Name = "tray link" }.Start();
        }

        void Read()
        {
            string line;
            while ((line = input.ReadLine()) != null)
            {
                var message = Json.Parse(line);
                if (Json.Bool(message, "toggle"))
                {
                    dispatcher.BeginInvoke(new Action(() => Toggled?.Invoke()));
                    continue;
                }
                if (!(Json.Get(message, "id") is int id)) continue;
                Action<object, string> done;
                lock (waiting)
                {
                    if (!waiting.TryGetValue(id, out done)) continue;
                    waiting.Remove(id);
                }
                var reply = Json.Get(message, "reply");
                var error = Json.Str(message, "error");
                dispatcher.BeginInvoke(new Action(() => done(reply, error)));
            }
            dispatcher.BeginInvoke(new Action(() => Gone?.Invoke()));
        }

        void Send(string key, object value, Action<object, string> done)
        {
            int id;
            lock (waiting)
            {
                id = ++next;
                waiting[id] = done;
            }
            try
            {
                lock (output) output.WriteLine(Json.Write(Json.Make(("id", id), (key, value))));
            }
            catch (IOException e)
            {
                lock (waiting) waiting.Remove(id);
                done(null, e.Message);
            }
        }

        public void State(Action<object, string> done) => Send("state", true, done);

        /// The owner's reply as an object, or null with the reason it is missing.
        public void Ask(string domain, object request, Action<object, string> done) =>
            Send("ask", Json.Make(("domain", domain), ("request", request)),
                (reply, error) => done(reply, error ?? (reply == null ? "tsync is not answering" : null)));

        /// "" once done; for a copy that failed, its reason.
        public void Run(object action, Action<string> done) =>
            Send("run", action, (reply, error) => done?.Invoke(error ?? (reply as string ?? "")));
    }
}
