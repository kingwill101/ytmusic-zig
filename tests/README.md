# Android host checks

Build the dynamic library from the repository root with Zig 0.16. Set
`ANDROID_NDK_HOME` to the NDK directory. The following commands target
an ARM64 phone from a Linux x86-64 host.

```
zig build -Dtarget=aarch64-linux-android -Dndk="$ANDROID_NDK_HOME" -Dlinkage=dynamic -Doptimize=ReleaseFast
"$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android29-clang" tests/android_host.c -Lzig-out/lib -lytmusic -o zig-out/host
adb shell mkdir -p /data/local/tmp/ytmusic-host
adb push zig-out/host zig-out/lib/libytmusic.so /data/local/tmp/ytmusic-host/
adb shell 'cd /data/local/tmp/ytmusic-host && LD_LIBRARY_PATH=. ./host'
adb shell 'cd /data/local/tmp/ytmusic-host && LD_LIBRARY_PATH=. ./host xyTlsLakoCU'
```

The first process installs its own signal dispositions and checks that
client creation preserves them. The second uses default dispositions and
requires network access. It verifies native resolution and the presence of
the renewal client field without printing the stream URL.

On Linux, test timeout ownership with a deliberately slow replacement
for getaddrinfo linked only into the test executable.

```
zig test -fllvm -flld -lc tests/slow_dns.c --dep dns -Mroot=tests/dns_timeout.zig -D_GNU_SOURCE -Mdns=src/android_dns.zig
```

Android uses Bionic for hostname lookups. The caller waits at most eight
seconds per lookup. Cancellation or timeout releases the caller immediately.
Bionic may finish later, so each worker owns a copy of the hostname and
there is a process-wide limit of 16 pending lookups per library instance.

The library leaves custom and ignored SIGIO and SIGPIPE dispositions in
place. It installs a wake handler for default dispositions during its
first initialization. These handlers are process-wide and remain installed
for the lifetime of the loaded native library.
