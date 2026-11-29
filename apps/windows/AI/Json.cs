using System.Globalization;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace QuickSnap;

/// Small helpers for the loosely typed JSON of MCP, ACP and the CLIs.
static class Json
{
    /// No \uXXXX escapes for +, &, ' and friends: half of what we send is base64.
    public static readonly JsonSerializerOptions Options = new() { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };

    public static string Text(JsonNode node) => node.ToJsonString(Options);

    public static JsonObject? ParseObject(string text)
    {
        try { return JsonNode.Parse(text) as JsonObject; } catch { return null; }
    }

    public static JsonObject? Obj(this JsonNode? n) => n as JsonObject;
    public static JsonArray? Arr(this JsonNode? n) => n as JsonArray;

    public static string? Str(this JsonNode? n) =>
        n is JsonValue v && v.GetValueKind() == JsonValueKind.String ? v.GetValue<string>() : null;

    public static bool? Bool(this JsonNode? n) => n is JsonValue v ? v.GetValueKind() switch
    {
        JsonValueKind.True => true,
        JsonValueKind.False => false,
        _ => null,
    } : null;

    /// A number, or a string holding one (models send both).
    public static double? Num(this JsonNode? n)
    {
        if (n is not JsonValue v) return null;
        switch (v.GetValueKind())
        {
            case JsonValueKind.Number:
                return double.TryParse(v.ToJsonString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var d) ? d : null;
            case JsonValueKind.String:
                return double.TryParse(v.GetValue<string>(), NumberStyles.Float, CultureInfo.InvariantCulture, out var s)
                    && double.IsFinite(s) ? s : null;
            default:
                return null;
        }
    }

    public static IEnumerable<string> Strings(this JsonNode? n) =>
        n.Arr()?.Select(x => x.Str()).OfType<string>() ?? [];

    public static Dictionary<string, string> StringMap(this JsonNode? n)
    {
        var map = new Dictionary<string, string>();
        foreach (var (k, v) in n.Obj() ?? []) if (v.Str() is { } s) map[k] = s;
        return map;
    }

    /// Fixed decimals with a decimal point, whatever the user's region says.
    public static string F(double value, int decimals) => value.ToString("F" + decimals, CultureInfo.InvariantCulture);
}
