using System;
using System.Collections.Generic;
using System.Linq;
using System.Web.Script.Serialization;

namespace Tsync.Panel
{
    /// Lenient reads of JavaScriptSerializer's objects: a missing or mistyped
    /// field reads as absent, never as a crash.
    static class Json
    {
        static readonly JavaScriptSerializer serializer = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };

        public static object Parse(string text)
        {
            if (string.IsNullOrEmpty(text)) return null;
            try { return serializer.DeserializeObject(text); }
            catch (ArgumentException) { return null; }
            catch (InvalidOperationException) { return null; }
        }

        public static string Write(object value) => serializer.Serialize(value);

        public static object Get(object o, string key) =>
            o is Dictionary<string, object> d && d.TryGetValue(key, out var v) ? v : null;

        public static Dictionary<string, object> Obj(object o, string key) => Get(o, key) as Dictionary<string, object>;

        public static List<object> List(object o, string key) =>
            Get(o, key) is object[] a ? a.ToList() : new List<object>();

        public static string Str(object o, string key) => Get(o, key) as string;

        public static double Num(object o, string key, double fallback = 0)
        {
            switch (Get(o, key))
            {
                case int i: return i;
                case long l: return l;
                case decimal m: return (double)m;
                case double d: return d;
                default: return fallback;
            }
        }

        public static bool Has(object o, string key) => o is Dictionary<string, object> d && d.ContainsKey(key);

        public static bool Bool(object o, string key) => Get(o, key) is bool b && b;

        public static Dictionary<string, object> Make(params (string key, object value)[] fields) =>
            fields.ToDictionary(f => f.key, f => f.value);
    }
}
