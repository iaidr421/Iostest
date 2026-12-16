using System;
using System.IO;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Threading.Tasks;

namespace WdaHost
{
    public class WdaStatus
    {
        public bool Ready { get; set; }
        public string IosVersion { get; set; }
        public string DeviceName { get; set; }
        public string Message { get; set; }
    }

    public class AppInfo
    {
        public string BundleId { get; set; }
        public string Name { get; set; }
        public string ProcessArguments { get; set; }
    }

    public class WdaClient
    {
        private readonly HttpClient _http;
        private readonly AppConfig _config;

        public WdaClient(AppConfig config)
        {
            _config = config;
            _http = new HttpClient();
            _http.Timeout = TimeSpan.FromSeconds(config.HttpTimeoutSeconds);
        }

        public async Task<WdaStatus> GetStatusAsync()
        {
            string url = _config.WdaBaseUrl + "/status";
            string body = await SendAsync(HttpMethod.Get, url, null);

            WdaStatus status = new WdaStatus();
            using (JsonDocument doc = JsonDocument.Parse(body))
            {
                JsonElement value;
                if (!doc.RootElement.TryGetProperty("value", out value))
                {
                    throw new Exception("状态响应缺少 value 字段");
                }

                JsonElement ready;
                if (value.TryGetProperty("ready", out ready) && ready.ValueKind == JsonValueKind.True)
                {
                    status.Ready = true;
                }

                JsonElement message;
                if (value.TryGetProperty("message", out message) && message.ValueKind == JsonValueKind.String)
                {
                    status.Message = message.GetString();
                }

                JsonElement os;
                if (value.TryGetProperty("os", out os) && os.ValueKind == JsonValueKind.Object)
                {
                    JsonElement version;
                    if (os.TryGetProperty("version", out version) && version.ValueKind == JsonValueKind.String)
                    {
                        status.IosVersion = version.GetString();
                    }
                }

                JsonElement device;
                if (value.TryGetProperty("device", out device) && device.ValueKind == JsonValueKind.String)
                {
                    status.DeviceName = device.GetString();
                }
            }

            return status;
        }

        public async Task<string> CreateSessionAsync(string bundleId)
        {
            StringBuilder sb = new StringBuilder();
            sb.Append("{\"capabilities\":{\"alwaysMatch\":{");
            if (!string.IsNullOrEmpty(bundleId))
            {
                sb.Append("\"bundleId\":\"" + bundleId + "\",");
            }
            sb.Append("\"shouldWaitForQuiescence\":false,");
            sb.Append("\"waitForIdleTimeout\":0,");
            sb.Append("\"newCommandTimeout\":300");
            sb.Append("}}}");

            string url = _config.WdaBaseUrl + "/session";
            string body = await SendAsync(HttpMethod.Post, url, sb.ToString());

            using (JsonDocument doc = JsonDocument.Parse(body))
            {
                JsonElement value;
                if (!doc.RootElement.TryGetProperty("value", out value))
                {
                    throw new Exception("会话响应缺少 value 字段");
                }

                JsonElement sessionId;
                if (!value.TryGetProperty("sessionId", out sessionId))
                {
                    throw new Exception("会话响应缺少 sessionId 字段");
                }

                return sessionId.GetString();
            }
        }

        public async Task DeleteSessionAsync(string sessionId)
        {
            string url = _config.WdaBaseUrl + "/session/" + sessionId;
            await SendAsync(HttpMethod.Delete, url, null);
        }

        public async Task LaunchAppAsync(string sessionId, string bundleId)
        {
            string url = _config.WdaBaseUrl + "/session/" + sessionId + "/wda/apps/launch";
            string body = "{\"bundleId\":\"" + bundleId + "\"}";
            await SendAsync(HttpMethod.Post, url, body);
        }

        public async Task<string> GetSourceAsync(string sessionId)
        {
            string url = _config.WdaBaseUrl + "/session/" + sessionId + "/source";
            string body = await SendAsync(HttpMethod.Get, url, null);

            using (JsonDocument doc = JsonDocument.Parse(body))
            {
                JsonElement value;
                if (!doc.RootElement.TryGetProperty("value", out value))
                {
                    throw new Exception("页面源码响应缺少 value 字段");
                }

                return value.GetString();
            }
        }

        public async Task TapAsync(string sessionId, int x, int y)
        {
            string url = _config.WdaBaseUrl + "/session/" + sessionId + "/wda/tap/0";
            string body = "{\"x\":" + x + ",\"y\":" + y + "}";
            await SendAsync(HttpMethod.Post, url, body);
        }

        public async Task SwipeAsync(string sessionId, int fromX, int fromY, int toX, int toY, double durationSeconds)
        {
            string url = _config.WdaBaseUrl + "/session/" + sessionId + "/wda/dragfromtoforduration";
            string durationText = durationSeconds.ToString(System.Globalization.CultureInfo.InvariantCulture);
            string body = "{\"fromX\":" + fromX + ",\"fromY\":" + fromY + ",\"toX\":" + toX + ",\"toY\":" + toY + ",\"duration\":" + durationText + "}";
            await SendAsync(HttpMethod.Post, url, body);
        }

        public async Task HomeAsync(string sessionId)
        {
            string url = _config.WdaBaseUrl + "/wda/homescreen";
            string body = "{\"sessionId\":\"" + sessionId + "\"}";
            await SendAsync(HttpMethod.Post, url, body);
        }

        public async Task<AppInfo> GetActiveAppInfoAsync(string sessionId)
        {
            string url = _config.WdaBaseUrl + "/wda/activeAppInfo";
            string body = await SendAsync(HttpMethod.Get, url, null);

            AppInfo info = new AppInfo();
            using (JsonDocument doc = JsonDocument.Parse(body))
            {
                JsonElement value;
                if (!doc.RootElement.TryGetProperty("value", out value))
                {
                    return info;
                }

                JsonElement bundleId;
                if (value.TryGetProperty("bundleId", out bundleId) && bundleId.ValueKind == JsonValueKind.String)
                {
                    info.BundleId = bundleId.GetString();
                }

                JsonElement name;
                if (value.TryGetProperty("name", out name) && name.ValueKind == JsonValueKind.String)
                {
                    info.Name = name.GetString();
                }
            }

            return info;
        }

        public async Task SaveScreenshotAsync(string filePath)
        {
            string url = _config.WdaBaseUrl + "/screenshot";
            string body = await SendAsync(HttpMethod.Get, url, null);

            string base64;
            using (JsonDocument doc = JsonDocument.Parse(body))
            {
                JsonElement value;
                if (!doc.RootElement.TryGetProperty("value", out value))
                {
                    throw new Exception("截图响应缺少 value 字段");
                }

                base64 = value.GetString();
            }

            byte[] bytes = Convert.FromBase64String(base64);

            string directory = Path.GetDirectoryName(filePath);
            if (!string.IsNullOrEmpty(directory) && !Directory.Exists(directory))
            {
                Directory.CreateDirectory(directory);
            }

            File.WriteAllBytes(filePath, bytes);
        }

        private async Task<string> SendAsync(HttpMethod method, string url, string jsonBody)
        {
            HttpRequestMessage request = new HttpRequestMessage(method, url);
            if (jsonBody != null)
            {
                request.Content = new StringContent(jsonBody, Encoding.UTF8, "application/json");
            }

            HttpResponseMessage response = await _http.SendAsync(request);
            string content = await response.Content.ReadAsStringAsync();

            if (!response.IsSuccessStatusCode)
            {
                throw new Exception("HTTP " + (int)response.StatusCode + " " + method.Method + " " + url + " -> " + Truncate(content, 300));
            }

            return content;
        }

        private string Truncate(string text, int maxLength)
        {
            if (text == null)
            {
                return "";
            }

            if (text.Length <= maxLength)
            {
                return text;
            }

            return text.Substring(0, maxLength) + "...";
        }
    }
}
