using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Threading;
using System.Threading.Tasks;

namespace EthernetFirst {
    public static class Probe {
        // Bind both source and egress interface: a normal TCP test may follow the VPN.
        // 1 = reachable, 0 = failed, -1 = locally blocked/unknown (never force failover).
        // Returns immediately as soon as the fastest target connects instead of waiting for slow/blocked ones.
        public static int Check(int index, string source, string[] targets, int timeoutMs) {
            if (targets == null || targets.Length == 0 || string.IsNullOrEmpty(source)) return 0;
            using (CancellationTokenSource cts = new CancellationTokenSource()) {
                List<Task<int>> pending = new List<Task<int>>(targets.Length);
                for (int n = 0; n < targets.Length; n++) {
                    string target = targets[n];
                    if (!string.IsNullOrEmpty(target)) {
                        pending.Add(One(index, source, target, timeoutMs, cts.Token));
                    }
                }
                bool sawBlocked = false;
                while (pending.Count > 0) {
                    Task<int> finished = Task.WhenAny(pending).GetAwaiter().GetResult();
                    pending.Remove(finished);
                    int result = finished.GetAwaiter().GetResult();
                    if (result == 1) {
                        cts.Cancel();
                        return 1;
                    }
                    if (result == -1) sawBlocked = true;
                }
                return sawBlocked ? -1 : 0;
            }
        }

        public static int[] CheckMany(int[] indices, string[] sources, string[][] targetSets, int timeoutMs) {
            if (indices == null || sources == null || targetSets == null) return new int[0];
            int count = indices.Length;
            if (count == 0) return new int[0];
            Task<int>[] jobs = new Task<int>[count];
            for (int i = 0; i < count; i++) {
                int idx = indices[i];
                string src = sources[i];
                string[] tgts = targetSets[i];
                jobs[i] = Task.Run(delegate { return Check(idx, src, tgts, timeoutMs); });
            }
            Task.WaitAll(jobs);
            int[] results = new int[count];
            for (int i = 0; i < count; i++) {
                results[i] = jobs[i].Result;
            }
            return results;
        }

        private static async Task<int> One(int index, string source, string target, int timeoutMs, CancellationToken cancel) {
            IPAddress local = IPAddress.Parse(source);
            IPAddress remote = IPAddress.Parse(target);
            using (Socket socket = new Socket(local.AddressFamily, SocketType.Stream, ProtocolType.Tcp)) {
                try {
                    SocketOptionLevel level = local.AddressFamily == AddressFamily.InterNetwork
                        ? SocketOptionLevel.IP
                        : SocketOptionLevel.IPv6;
                    int value = local.AddressFamily == AddressFamily.InterNetwork
                        ? IPAddress.HostToNetworkOrder(index)
                        : index;
                    socket.SetSocketOption(level, (SocketOptionName)31, value); // IP[V6]_UNICAST_IF
                    socket.Bind(new IPEndPoint(local, 0));
                    using (cancel.Register(delegate { try { socket.Close(); } catch { } })) {
                        Task connect = Task.Factory.FromAsync(socket.BeginConnect, socket.EndConnect, new IPEndPoint(remote, 443), null);
                        Task delay = Task.Delay(timeoutMs, cancel);
                        Task completed = await Task.WhenAny(connect, delay).ConfigureAwait(false);
                        if (completed != connect) {
                            Task ignoredTask = connect.ContinueWith(
                                delegate(Task t) { Exception ignored = t.Exception; },
                                TaskContinuationOptions.OnlyOnFaulted);
                            return 0;
                        }
                        await connect.ConfigureAwait(false);
                        return socket.Connected ? 1 : 0;
                    }
                } catch (SocketException ex) {
                    if (cancel.IsCancellationRequested) return 0;
                    return ex.SocketErrorCode == SocketError.AccessDenied ? -1 : 0;
                } catch (ObjectDisposedException) {
                    return 0;
                } catch (OperationCanceledException) {
                    return 0;
                }
            }
        }
    }

    public static class NetworkWatch {
        private static readonly object Sync = new object();
        private static readonly AutoResetEvent Signal = new AutoResetEvent(false);
        private static bool Started;

        private static void OnAddressChanged(object sender, EventArgs e) {
            Signal.Set();
        }

        private static void OnAvailabilityChanged(object sender, NetworkAvailabilityEventArgs e) {
            Signal.Set();
        }

        public static void Start() {
            lock (Sync) {
                if (Started) return;
                NetworkChange.NetworkAddressChanged += OnAddressChanged;
                NetworkChange.NetworkAvailabilityChanged += OnAvailabilityChanged;
                Started = true;
            }
        }

        public static void Stop() {
            lock (Sync) {
                if (!Started) return;
                NetworkChange.NetworkAddressChanged -= OnAddressChanged;
                NetworkChange.NetworkAvailabilityChanged -= OnAvailabilityChanged;
                Started = false;
            }
        }

        public static void Drain() {
            Signal.Reset();
        }

        public static bool WaitSignal(int timeoutMs, int coalesceMs) {
            if (!Signal.WaitOne(timeoutMs)) return false;
            if (coalesceMs > 0) {
                Stopwatch clock = Stopwatch.StartNew();
                int maxCoalesce = coalesceMs * 4;
                while (clock.ElapsedMilliseconds < maxCoalesce && Signal.WaitOne(coalesceMs)) { }
            }
            return true;
        }
    }
}
