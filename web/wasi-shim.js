// Minimal wasi_snapshot_preview1 implementation for the browser.
//
// Covers what the ytmusic wasm module actually uses: stdio to the
// console, wall/monotonic clocks, and OS randomness. There are no
// filesystem preopens and no sockets: HTTP goes through the
// `ytm.fetch` host import (see app.js), and the library's web path
// opens no files (in-memory caches only). Unimplemented calls
// return WASI errno values instead of throwing, so libc fallbacks
// behave as they would on a restricted host.

const ERRNO_SUCCESS = 0;
const ERRNO_BADF = 8;
const ERRNO_NOENT = 44;
const ERRNO_NOSYS = 52;
const ERRNO_NOTSUP = 58;
const ERRNO_SPIPE = 70;

export function createWasiShim(getExports) {
  const dv = () => new DataView(getExports().memory.buffer);
  const u8 = () => new Uint8Array(getExports().memory.buffer);
  const setU32 = (ptr, v) => dv().setUint32(ptr, v, true);
  const setU64 = (ptr, v) => dv().setBigUint64(ptr, BigInt(v), true);

  const argv0 = 'ytmusic-web';

  function readIovs(iovsPtr, iovsLen) {
    const view = dv();
    const chunks = [];
    let total = 0;
    for (let i = 0; i < iovsLen; i++) {
      const ptr = view.getUint32(iovsPtr + i * 8, true);
      const len = view.getUint32(iovsPtr + i * 8 + 4, true);
      chunks.push(new Uint8Array(getExports().memory.buffer, ptr, len));
      total += len;
    }
    return { chunks, total };
  }

  const imports = {
    args_sizes_get(argcPtr, argvBufSizePtr) {
      setU32(argcPtr, 1);
      setU32(argvBufSizePtr, argv0.length + 1);
      return ERRNO_SUCCESS;
    },
    args_get(argvPtr, argvBufPtr) {
      const view = dv();
      view.setUint32(argvPtr, argvBufPtr, true);
      const bytes = new TextEncoder().encode(argv0 + '\0');
      u8().set(bytes, argvBufPtr);
      return ERRNO_SUCCESS;
    },
    environ_sizes_get(countPtr, bufSizePtr) {
      setU32(countPtr, 0);
      setU32(bufSizePtr, 0);
      return ERRNO_SUCCESS;
    },
    environ_get() {
      return ERRNO_SUCCESS;
    },
    clock_res_get(_id, resultPtr) {
      setU64(resultPtr, 1);
      return ERRNO_SUCCESS;
    },
    clock_time_get(id, _precision, resultPtr) {
      const ns = id === 0 ? Date.now() * 1e6 : performance.now() * 1e6;
      setU64(resultPtr, Math.trunc(ns));
      return ERRNO_SUCCESS;
    },
    fd_write(fd, iovsPtr, iovsLen, nwrittenPtr) {
      if (fd > 2) return ERRNO_BADF;
      const { chunks, total } = readIovs(iovsPtr, iovsLen);
      const merged = new Uint8Array(total);
      let off = 0;
      for (const c of chunks) { merged.set(c, off); off += c.length; }
      const text = new TextDecoder().decode(merged);
      if (fd === 2) console.error(text.trimEnd());
      else console.log(text.trimEnd());
      setU32(nwrittenPtr, total);
      return ERRNO_SUCCESS;
    },
    fd_read(fd, _iovsPtr, _iovsLen, nreadPtr) {
      if (fd !== 0) return ERRNO_BADF;
      setU32(nreadPtr, 0); // stdin: immediate EOF
      return ERRNO_SUCCESS;
    },
    fd_close(fd) {
      return fd <= 2 ? ERRNO_SUCCESS : ERRNO_BADF;
    },
    fd_fdstat_get(fd, resultPtr) {
      if (fd > 2) return ERRNO_BADF;
      const view = dv();
      for (let i = 0; i < 24; i++) view.setUint8(resultPtr + i, 0);
      view.setUint8(resultPtr, 2); // character device
      view.setBigUint64(resultPtr + 8, 0xffffffffffffffffn, true);
      view.setBigUint64(resultPtr + 16, 0xffffffffffffffffn, true);
      return ERRNO_SUCCESS;
    },
    fd_seek() { return ERRNO_SPIPE; },
    fd_tell() { return ERRNO_SPIPE; },
    fd_sync(fd) { return fd <= 2 ? ERRNO_SUCCESS : ERRNO_BADF; },
    fd_datasync(fd) { return fd <= 2 ? ERRNO_SUCCESS : ERRNO_BADF; },
    fd_prestat_get() { return ERRNO_BADF; }, // no preopened directories
    fd_prestat_dir_name() { return ERRNO_BADF; },
    fd_readdir() { return ERRNO_BADF; },
    fd_renumber() { return ERRNO_BADF; },
    fd_filestat_get() { return ERRNO_BADF; },
    fd_filestat_set_size() { return ERRNO_BADF; },
    fd_filestat_set_times() { return ERRNO_BADF; },
    fd_pread() { return ERRNO_BADF; },
    fd_pwrite() { return ERRNO_BADF; },
    path_open() { return ERRNO_NOENT; },
    path_create_directory() { return ERRNO_NOENT; },
    path_remove_directory() { return ERRNO_NOENT; },
    path_unlink_file() { return ERRNO_NOENT; },
    path_filestat_get() { return ERRNO_NOENT; },
    path_filestat_set_times() { return ERRNO_NOENT; },
    path_link() { return ERRNO_NOTSUP; },
    path_readlink() { return ERRNO_NOENT; },
    path_rename() { return ERRNO_NOTSUP; },
    path_symlink() { return ERRNO_NOTSUP; },
    poll_oneoff(_inPtr, _outPtr, _nsubscriptions, neventsPtr) {
      setU32(neventsPtr, 0);
      return ERRNO_SUCCESS;
    },
    proc_exit(code) {
      const e = new Error(`wasi proc_exit(${code})`);
      e.wasiExit = code;
      throw e;
    },
    sched_yield() { return ERRNO_SUCCESS; },
    random_get(bufPtr, len) {
      let off = 0;
      while (off < len) {
        const take = Math.min(len - off, 65536);
        const chunk = new Uint8Array(take);
        crypto.getRandomValues(chunk);
        u8().set(chunk, bufPtr + off);
        off += take;
      }
      return ERRNO_SUCCESS;
    },
    sock_accept() { return ERRNO_NOTSUP; },
    sock_recv() { return ERRNO_NOTSUP; },
    sock_send() { return ERRNO_NOTSUP; },
    sock_shutdown() { return ERRNO_NOTSUP; },
  };
  // Any other preview1 entry point the linker pulled in: report
  // NOSYS rather than crashing instantiation of the whole module.
  return new Proxy(imports, {
    get(target, prop) {
      if (prop in target) return target[prop];
      if (typeof prop === 'string' && /^[a-z_]+$/.test(prop)) {
        return () => ERRNO_NOSYS;
      }
      return undefined;
    },
  });
}
