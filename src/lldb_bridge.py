"""独立 LLDB 会话。通过固定请求形状启动、附加或连接调试目标。"""
import importlib.util
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import time

windows = sys.platform == 'win32'


class WindowsChannel:
    def __init__(self):
        import msvcrt
        # 协议独占原管道，避免 LLDB 或被调试程序的输出混入快照。
        self.output = os.fdopen(os.dup(1), 'wb')
        os.dup2(2, 1, inheritable=False)
        os.set_inheritable(2, False)
        self.input = os.dup(0)
        self.handle = msvcrt.get_osfhandle(self.input)
        with open(os.devnull, 'rb') as empty:
            os.dup2(empty.fileno(), 0, inheritable=False)

    def sendall(self, packet):
        self.output.write(packet)
        self.output.flush()

    def poll(self):
        # Windows 的 select 只接受套接字。PeekNamedPipe 不会消费半条命令。
        import _winapi
        available = _winapi.PeekNamedPipe(self.handle)[0]
        if available:
            return os.read(self.input, min(available, 4096))
        time.sleep(0.06)
        return None


def send(**data):
    channel.sendall((json.dumps(data, ensure_ascii=False) + '\n').encode('utf-8', 'replace'))


def windows_args(text):
    import ctypes
    split = ctypes.windll.shell32.CommandLineToArgvW
    split.argtypes = (ctypes.c_wchar_p, ctypes.POINTER(ctypes.c_int))
    split.restype = ctypes.POINTER(ctypes.c_wchar_p)
    count = ctypes.c_int()
    argv = split('app ' + text, ctypes.byref(count))
    if not argv:
        raise ctypes.WinError()
    try:
        return argv[1:count.value]
    finally:
        ctypes.windll.kernel32.LocalFree(ctypes.cast(argv, ctypes.c_void_p))


def parse_request(argv):
    if len(argv) < 7:
        raise ValueError('调试请求参数不完整')
    kind, path, args, cwd, pid, endpoint = argv[1:7]
    arch = argv[7] if len(argv) > 7 else ''
    if kind not in ('remote', 'launch', 'attach', 'reconnect') or not path or '\x00' in path or '\x00' in cwd:
        raise ValueError('调试请求无效')
    if any(char in args for char in '\x00\n\r;&|><`$'):
        raise ValueError('启动参数包含不允许的 shell 控制符')
    parsed_args = windows_args(args) if windows and args else args.split()
    parsed_pid = None
    if kind == 'attach':
        if not pid.isdigit() or int(pid) == 0 or (windows and int(pid) > 0xffffffff):
            raise ValueError('PID 无效')
        parsed_pid = int(pid)
    if kind in ('remote', 'reconnect') and not endpoint:
        raise ValueError('调试端点为空')
    if arch not in ('', 'arm64', 'x86_64'):
        raise ValueError('调试架构无效')
    return dict(kind=kind, path=path, args=parsed_args, cwd=cwd or None, pid=parsed_pid, endpoint=endpoint, arch=arch)


# 保持 DLL 搜索目录生效，LLDB 会在首次使用时加载其他插件。
dll_dirs = []


def windows_lldb(override):
    version = f'python{sys.version_info.major}.{sys.version_info.minor}'
    local = Path(sys.argv[0]).parent / 'kunaui-lldb' / 'bin'
    package = None
    if override:
        package = Path(override)
        if not package.is_absolute() or not (package / 'lldb' / '__init__.py').is_file():
            raise ImportError('KUNA_LLDB_PYTHON 应指向包含 lldb 模块的绝对目录')
        sys.path.insert(0, str(package))
    elif (spec := importlib.util.find_spec('lldb')) and spec.origin:
        package = Path(spec.origin).parent.parent

    # 只添加与选定模块配套的 DLL 目录，防止多套 LLVM 的 liblldb.dll 混用。
    bins = []
    if package:
        bins.append(package)
        for parent in (package, *package.parents):
            if parent.name.lower() == 'lib':
                bins.append(parent.parent / 'bin')
                break
    bins.append(local)
    bins.extend(Path(item.strip('"')) for item in os.get_exec_path())
    if os.getenv('ProgramFiles'):
        bins.append(Path(os.environ['ProgramFiles']) / 'LLVM' / 'bin')
    for directory in dict.fromkeys(bins):
        if not directory.is_absolute():
            continue
        exe = directory / 'lldb.exe'
        if not (directory / 'liblldb.dll').is_file() and not exe.is_file():
            continue
        if not package:
            lib = directory.parent / 'lib'
            for candidate in (lib / 'site-packages', lib / version / 'site-packages', directory):
                if (candidate / 'lldb' / '__init__.py').is_file():
                    package = candidate
                    break
            if not package and exe.is_file():
                path = subprocess.check_output([str(exe), '--no-lldbinit', '-P'], timeout=5,
                                               creationflags=subprocess.CREATE_NO_WINDOW, encoding='utf-8')
                candidate = Path(path.strip())
                if candidate.is_absolute() and (candidate / 'lldb' / '__init__.py').is_file():
                    package = candidate
            if not package:
                continue
            sys.path.insert(0, str(package))
        dll_dirs.append(os.add_dll_directory(str(directory)))
        break


def load_api():
    # 允许指定与本机 Python 匹配的 LLDB 模块目录。
    override = os.getenv('KUNA_LLDB_PYTHON')
    if windows:
        windows_lldb(override)
    elif override:
        if not os.path.isabs(override) or not os.path.isfile(os.path.join(override, 'lldb', '__init__.py')):
            raise ImportError('KUNA_LLDB_PYTHON 应指向包含 lldb 模块的绝对目录')
        sys.path.insert(0, override)
    elif not importlib.util.find_spec('lldb'):
        version = f'python{sys.version_info.major}.{sys.version_info.minor}'
        roots = [
            os.path.join(os.path.dirname(sys.argv[0]), 'kunaui-lldb', 'lib', version, 'site-packages'),
            f'/opt/homebrew/opt/llvm/lib/{version}/site-packages',
            f'/usr/local/opt/llvm/lib/{version}/site-packages',
        ]
        for root in roots:
            if os.path.isfile(os.path.join(root, 'lldb', '__init__.py')):
                sys.path.insert(0, root)
                break
        else:
            commands = [['lldb', '--no-lldbinit', '-P']]
            if sys.platform == 'darwin':
                for xcrun in ('xcrun', '/usr/bin/xcrun'):
                    try:
                        lldb_exe = subprocess.check_output([xcrun, '--find', 'lldb'], timeout=5, text=True).strip()
                        commands.insert(0, [lldb_exe, '--no-lldbinit', '-P'])
                        break
                    except (OSError, subprocess.SubprocessError):
                        continue
            for command in commands:
                try:
                    path = subprocess.check_output(command, timeout=5, text=True).strip()
                except (OSError, subprocess.SubprocessError):
                    continue
                if os.path.isfile(os.path.join(path, 'lldb', '__init__.py')):
                    sys.path.insert(0, path)
                    break
    import lldb
    return lldb


def arch_matches(selected, triple):
    arch = triple.split('-', 1)[0].lower()
    if selected == 'arm64':
        return arch in ('arm64', 'aarch64')
    if selected == 'x86_64':
        return arch in ('x86_64', 'amd64')
    return arch == selected.lower()


def check(error):
    if error.Fail():
        raise RuntimeError(error.GetCString() or 'LLDB 操作失败')


def label(text):
    return (text or '')[:160].replace('\n', ' ')


class Session:
    def __init__(self, debugger, request):
        self.listener = debugger.GetListener()
        self.breakpoints = {}
        self.frame = 0
        self.watches = []
        self.watch_revision = 0
        self.last = None
        self.transition = False
        self.arch = request.get('arch') or ''
        self.target = debugger.CreateTargetWithFileAndArch(request['path'], self.arch) if self.arch else debugger.CreateTarget(request['path'])
        if not self.target or self.target.GetNumModules() == 0:
            raise RuntimeError('无法载入本地目标文件')
        self.module = self.target.GetModuleAtIndex(0)
        error = api.SBError()
        kind = request['kind']
        if kind in ('remote', 'reconnect'):
            self.process = self.target.ConnectRemote(self.listener, 'connect://' + request['endpoint'], 'gdb-remote', error)
        elif kind == 'launch':
            # Launch 自动添加可执行文件名。停在入口，便于设置首个断点。
            stream = os.devnull if windows else None
            flags = api.eLaunchFlagDisableSTDIO if windows else 0
            self.process = self.target.Launch(self.listener, request['args'], None, stream, stream, stream,
                                              request['cwd'], flags, True, error)
        else:
            self.process = self.target.AttachToProcessWithID(self.listener, request['pid'], error)
        check(error)
        if not self.process:
            raise RuntimeError('无法启动、附加或连接调试目标')
        if kind not in ('remote', 'reconnect') and not self._verify_architecture():
            try:
                self.process.Detach()
            finally:
                raise RuntimeError('调试进程架构与选中 Mach-O 架构不匹配')

    def _verify_architecture(self):
        if not self.arch:
            return True
        triple = self.target.GetTriple() or ''
        if not arch_matches(self.arch, triple):
            return False
        process_triple = self.process.GetProcessInfo().GetTriple() or ''
        return bool(process_triple) and arch_matches(self.arch, process_triple)

    def address(self, addr):
        if not addr or addr.GetModule() != self.module:
            return None
        value = addr.GetFileAddress()
        return None if value == api.LLDB_INVALID_ADDRESS else value

    def breakpoint(self, action, va):
        if self.arch and not self._verify_architecture():
            raise RuntimeError('调试进程架构与选中 Mach-O 架构不匹配')
        if va in self.breakpoints:
            bp = self.breakpoints[va]
            if action in ('enable', 'disable'):
                bp.SetEnabled(action == 'enable')
                if bp.IsEnabled() != (action == 'enable'):
                    raise RuntimeError('无法切换断点状态')
            else:
                if not self.target.BreakpointDelete(bp.GetID()):
                    raise RuntimeError('无法删除断点')
                del self.breakpoints[va]
            return
        if action != 'toggle':
            raise RuntimeError('断点已移除')
        if len(self.breakpoints) >= 128:
            raise RuntimeError('本会话已设置 128 个断点')
        address = self.module.ResolveFileAddress(va)
        if not address or address.GetLoadAddress(self.target) == api.LLDB_INVALID_ADDRESS:
            raise RuntimeError('目标映像未加载，或地址不在当前映像内')
        bp = self.target.BreakpointCreateBySBAddress(address)
        if not bp or bp.GetNumResolvedLocations() == 0:
            if bp:
                self.target.BreakpointDelete(bp.GetID())
            raise RuntimeError('断点未解析，请确认本地映像与远程版本一致')
        self.breakpoints[va] = bp

    def read_memory(self, frame, item):
        name = item['reg']
        address = item['offset']
        size = 16
        if name:
            reg = frame.FindRegister(name.lower()) if frame else None
            if not reg:
                return dict(message='当前帧无此寄存器')
            error = api.SBError()
            address += reg.GetValueAsUnsigned(error)
            if error.Fail():
                return dict(message='寄存器不可用')
        if address < 0 or address + size > 1 << (8 * self.target.GetAddressByteSize()):
            return dict(message='地址越界')
        error = api.SBError()
        data = self.process.ReadMemory(address, size, error)
        if error.Fail() or not data or len(data) != size:
            return dict(address=address, message=label(error.GetCString()) or '读取不完整')
        return dict(address=address, value=data.hex(' '))

    def command(self, line):
        action, _, value = line.partition(' ')
        # watches 负载是 JSON，需要保留内部空格。
        if action == 'detach':
            check(self.process.Detach())
            return False
        if action == 'pause':
            check(self.process.Stop())
        elif self.process.GetState() not in stopped:
            raise RuntimeError('请先暂停目标进程')
        elif action == 'resume':
            check(self.process.Continue())
        elif action in ('into', 'over', 'out'):
            error = api.SBError()
            thread = self.process.GetSelectedThread()
            if action != 'out':
                thread.StepInstruction(action == 'over', error)
            elif self.frame:
                thread.StepOutOfFrame(thread.GetFrameAtIndex(self.frame), error)
            else:
                thread.StepOut(error)
            check(error)
        elif action == 'thread':
            if not self.process.SetSelectedThreadByID(int(value)):
                raise RuntimeError('该线程已退出')
            self.frame = 0
        elif action == 'frame':
            index = int(value)
            if not 0 <= index < min(48, self.process.GetSelectedThread().GetNumFrames()):
                raise RuntimeError('栈帧已失效')
            self.frame = index
        elif action == 'watches':
            revision, _, payload = value.partition(' ')
            items = json.loads(payload)
            if not isinstance(items, list) or len(items) > 16:
                raise RuntimeError('最多观察 16 个地址')
            self.watch_revision = int(revision)
            self.watches = items
        elif action in ('toggle', 'delete', 'enable', 'disable'):
            self.breakpoint(action, int(value))
        else:
            raise RuntimeError('未知调试操作')
        # 异步单步返回时旧线程可能已失效，等状态事件再读取栈帧。
        self.transition = action in ('resume', 'pause', 'into', 'over', 'out')
        return True

    def snapshot(self, force, message):
        p = self.process
        state = p.GetState()
        stamp = (state, p.GetStopID())
        if not force and stamp == self.last:
            return True
        if stamp != self.last:
            self.frame = 0
        self.last = stamp
        if state in (api.eStateExited, api.eStateDetached, api.eStateInvalid, api.eStateUnloaded):
            send(state='closed', message=message or p.GetExitDescription() or '目标已退出或断开连接')
            return False
        if state == api.eStateConnected:
            raise RuntimeError('debugserver 尚未附加进程，请在设备上先附加目标')
        if self.arch and not self._verify_architecture():
            raise RuntimeError('调试进程架构与选中 Mach-O 架构不匹配')
        disabled = [va for va, bp in self.breakpoints.items() if not bp.IsEnabled()]
        data = dict(pid=p.GetProcessID(), breaks=list(self.breakpoints), disabled=disabled,
                    watch_revision=self.watch_revision, message=message)
        if state not in stopped:
            send(state='running', **data)
            return True
        thread = p.GetSelectedThread()
        if not thread and p.GetNumThreads():
            thread = p.GetThreadAtIndex(0)
        threads = []
        for i in range(min(128, p.GetNumThreads())):
            item = p.GetThreadAtIndex(i)
            threads.append(dict(id=item.GetThreadID(), name=label(item.GetName() or item.GetQueueName())))
        frames = []
        for i in range(min(48, thread.GetNumFrames())):
            frame = thread.GetFrameAtIndex(i)
            module = frame.GetModule().GetFileSpec().GetFilename()
            frames.append(dict(pc=frame.GetPC(), va=self.address(frame.GetPCAddress()),
                               name=label(frame.GetFunctionName()), module=label(module)))
        registers = []
        if self.frame >= len(frames):
            self.frame = 0
        selected = thread.GetFrameAtIndex(self.frame) if frames else None
        if selected:
            group = selected.GetRegisters().GetValueAtIndex(0)
            for i in range(min(64, group.GetNumChildren())):
                reg = group.GetChildAtIndex(i)
                registers.append(dict(name=label(reg.GetName()), value=label(reg.GetValue())))
        memory = [self.read_memory(selected, item) for item in self.watches] if selected else []
        send(state='stopped', tid=thread.GetThreadID(), reason=label(thread.GetStopDescription(160)),
             threads=threads, frames=frames, frame=self.frame, registers=registers, memory=memory, **data)
        return True

    def run(self):
        pending = b''
        force = True
        while True:
            message = ''
            if windows:
                packet = channel.poll()
            else:
                packet = channel.recv(1024) if select.select([channel], [], [], 0.06)[0] else None
            if packet is not None:
                if not packet:
                    return
                pending += packet
                while b'\n' in pending:
                    line, pending = pending.split(b'\n', 1)
                    try:
                        if not self.command(line.decode()):
                            send(state='closed', message='已分离，目标进程继续运行')
                            return
                    except RuntimeError as exc:
                        message = str(exc)
                    force = True
            # LLDB 在消费进程事件后才更新公开状态。
            event = api.SBEvent()
            for _ in range(64):
                if not self.listener.GetNextEvent(event):
                    break
                if api.SBProcess.EventIsProcessEvent(event) and event.GetType() & api.SBProcess.eBroadcastBitStateChanged:
                    self.transition = False
                    force = True
            if self.transition:
                continue
            if not self.snapshot(force, message):
                return
            force = False


def main():
    global api, stopped
    request = parse_request(sys.argv)
    try:
        api = load_api()
        api.SBDebugger.Initialize()
    except (ImportError, AttributeError, OSError, subprocess.SubprocessError) as exc:
        hint = '请安装匹配 Python 3 的 LLDB 或设置 KUNA_LLDB_PYTHON'
        if windows:
            hint = '请检查 Python 与 LLDB 的版本和架构、KUNA_LLDB_PYTHON 及 PATH 中的 LLVM\\bin'
        send(state='failed', message=hint + ' · ' + label(str(exc)))
        return
    stopped = (api.eStateStopped, api.eStateCrashed, api.eStateSuspended)
    debugger = api.SBDebugger.Create(False)
    debugger.SetAsync(True)
    debugger.SkipLLDBInitFiles(True)
    debugger.SkipAppInitFiles(True)
    session = None
    try:
        session = Session(debugger, request)
        session.run()
    finally:
        if session and session.process.GetState() in (*stopped, api.eStateRunning, api.eStateStepping):
            session.process.Detach()
        api.SBDebugger.Destroy(debugger)
        api.SBDebugger.Terminate()


if __name__ == '__main__':
    # python -c 会在应用路径前插入一个额外的 argv[0]。
    if sys.argv[0] == '-c':
        sys.argv.pop(0)
    channel = WindowsChannel() if windows else socket.socket(fileno=0)
    try:
        main()
    except (BrokenPipeError, ConnectionResetError):
        pass
    except Exception as exc:
        send(state='failed', message=label(str(exc)))
