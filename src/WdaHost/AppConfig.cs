using System;
using System.IO;
using System.Text.Json;

namespace WdaHost
{
    public class AppConfig
    {
        public string WdaBaseUrl { get; set; }
        public string DeviceUdid { get; set; }
        public string TargetBundleId { get; set; }
        public int HttpTimeoutSeconds { get; set; }
        public int AppLaunchWaitMilliseconds { get; set; }
        public string LogDirectory { get; set; }
        public string OutputDirectory { get; set; }

        public AppConfig()
        {
            WdaBaseUrl = "http://127.0.0.1:8100";
            DeviceUdid = "";
            TargetBundleId = "com.xingin.discover";
            HttpTimeoutSeconds = 30;
            AppLaunchWaitMilliseconds = 3000;
            LogDirectory = "logs";
            OutputDirectory = "screenshots";
        }

        public static AppConfig Load()
        {
            AppConfig config = new AppConfig();

            string path = Path.Combine(AppContext.BaseDirectory, "config.json");
            if (!File.Exists(path))
            {
                path = Path.Combine(Directory.GetCurrentDirectory(), "config.json");
            }

            if (!File.Exists(path))
            {
                return config;
            }

            string json = File.ReadAllText(path);
            AppConfig loaded = JsonSerializer.Deserialize<AppConfig>(json);
            if (loaded == null)
            {
                return config;
            }

            if (string.IsNullOrEmpty(loaded.WdaBaseUrl))
            {
                loaded.WdaBaseUrl = config.WdaBaseUrl;
            }

            if (string.IsNullOrEmpty(loaded.TargetBundleId))
            {
                loaded.TargetBundleId = config.TargetBundleId;
            }

            if (loaded.HttpTimeoutSeconds <= 0)
            {
                loaded.HttpTimeoutSeconds = config.HttpTimeoutSeconds;
            }

            if (loaded.AppLaunchWaitMilliseconds <= 0)
            {
                loaded.AppLaunchWaitMilliseconds = config.AppLaunchWaitMilliseconds;
            }

            if (string.IsNullOrEmpty(loaded.LogDirectory))
            {
                loaded.LogDirectory = config.LogDirectory;
            }

            if (string.IsNullOrEmpty(loaded.OutputDirectory))
            {
                loaded.OutputDirectory = config.OutputDirectory;
            }

            return loaded;
        }

        public string ResolveDirectory(string directory)
        {
            if (Path.IsPathRooted(directory))
            {
                return directory;
            }

            return Path.Combine(AppContext.BaseDirectory, directory);
        }
    }
}
