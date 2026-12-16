using System;
using System.IO;
using System.Text;

namespace WdaHost
{
    public static class Logger
    {
        private static readonly object SyncRoot = new object();
        private static string _logFilePath = "";

        public static string LogFilePath
        {
            get { return _logFilePath; }
        }

        public static void Init(string directory)
        {
            lock (SyncRoot)
            {
                if (!Directory.Exists(directory))
                {
                    Directory.CreateDirectory(directory);
                }

                string fileName = DateTime.Now.ToString("yyyy-MM-dd") + ".log";
                _logFilePath = Path.Combine(directory, fileName);
            }
        }

        public static void Info(string message)
        {
            Write("INFO", message);
        }

        public static void Warn(string message)
        {
            Write("WARN", message);
        }

        public static void Error(string message)
        {
            Write("ERROR", message);
        }

        private static void Write(string level, string message)
        {
            string line = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss.fff") + " [" + level + "] " + message;

            lock (SyncRoot)
            {
                Console.WriteLine(line);

                if (_logFilePath != "")
                {
                    try
                    {
                        File.AppendAllText(_logFilePath, line + Environment.NewLine, Encoding.UTF8);
                    }
                    catch (Exception)
                    {
                        // 日志写入失败不影响主流程
                    }
                }
            }
        }
    }
}
