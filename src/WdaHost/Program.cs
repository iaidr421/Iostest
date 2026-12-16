using System;
using System.Diagnostics;
using System.IO;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

namespace WdaHost
{
    public class Program
    {
        public const string AppVersion = "0.1.0";

        // 当前处理的作品链接，异常时统一打印
        private static string _currentLink = "";

        public static async Task<int> Main(string[] args)
        {
            Stopwatch stopwatch = new Stopwatch();
            stopwatch.Start();

            Console.WriteLine("==========================================================");
            Console.WriteLine(" 小红书 iOS 自动浏览主机端   v" + AppVersion);
            Console.WriteLine("==========================================================");
            Console.WriteLine("");

            int exitCode = 0;
            AppConfig config = null;

            try
            {
                config = AppConfig.Load();
                Logger.Init(config.ResolveDirectory(config.LogDirectory));

                Logger.Info("程序版本: " + AppVersion);
                Logger.Info("WDA 地址: " + config.WdaBaseUrl);
                Logger.Info("目标应用: " + config.TargetBundleId);
                if (!string.IsNullOrEmpty(config.DeviceUdid))
                {
                    Logger.Info("目标设备: " + config.DeviceUdid);
                }

                WdaClient client = new WdaClient(config);

                WdaStatus status = await client.GetStatusAsync();
                if (!status.Ready)
                {
                    throw new Exception("WDA 会话未就绪: " + status.Message);
                }
                Logger.Info("WDA 就绪, iOS: " + status.IosVersion + ", 设备类型: " + status.DeviceName);

                string sessionId = await client.CreateSessionAsync(config.TargetBundleId);
                Logger.Info("会话已创建: " + sessionId);

                try
                {
                    await client.LaunchAppAsync(sessionId, config.TargetBundleId);
                    Logger.Info("已请求启动应用: " + config.TargetBundleId);

                    await Task.Delay(config.AppLaunchWaitMilliseconds);

                    AppInfo info = await client.GetActiveAppInfoAsync(sessionId);
                    Logger.Info("当前前台应用: " + info.BundleId + " (" + info.Name + ")");

                    if (info.BundleId != config.TargetBundleId)
                    {
                        Logger.Warn("前台应用与目标不一致，应用可能尚未完成启动");
                    }

                    string shotPath = Path.Combine(
                        config.ResolveDirectory(config.OutputDirectory),
                        "launch_" + DateTime.Now.ToString("yyyyMMdd_HHmmss") + ".png");
                    await client.SaveScreenshotAsync(shotPath);
                    Logger.Info("截图已保存: " + shotPath);
                }
                finally
                {
                    try
                    {
                        await client.DeleteSessionAsync(sessionId);
                        Logger.Info("会话已释放");
                    }
                    catch (Exception releaseEx)
                    {
                        Logger.Warn("释放会话失败: " + releaseEx.Message);
                    }
                }
            }
            catch (Exception ex)
            {
                exitCode = 1;
                Logger.Error("执行失败: " + ex.Message);
                Logger.Error("异常类型: " + ex.GetType().FullName);
                Logger.Error("作品链接: " + (_currentLink == "" ? "(本次未设置)" : _currentLink));

                if (ex.InnerException != null)
                {
                    Logger.Error("内部异常: " + ex.InnerException.Message);
                }

                if (ex is HttpRequestException)
                {
                    Logger.Error("提示: 请确认已执行 ios forward 8100 8100，且 WDA 正在手机上运行");
                }
            }
            finally
            {
                stopwatch.Stop();
                Logger.Info("总耗时: " + stopwatch.Elapsed.TotalSeconds.ToString("F1") + " 秒");
                Logger.Info("退出代码: " + exitCode);
                Logger.Info("日志文件: " + Logger.LogFilePath);

                Console.WriteLine("");
                Console.WriteLine("窗口将在 3 秒后关闭...");
                Thread.Sleep(3000);
            }

            return exitCode;
        }
    }
}
