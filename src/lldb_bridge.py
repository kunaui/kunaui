"""独立 LLDB 会话。通过固定请求形状启动、附加或连接调试目标。"""
import importlib.util
import json
import os
import select
import socket
import subprocess
import sys

channel = socket.socket(fileno=0)


def send(**data):
    channel.sendall((json.dumps(data, ensure_ascii=False) + '\n').encode('utf-8', 'replace'))


def parse_request(argv):
    if len(argv) < 7:
        raise ValueError('调试请求参数不完整')
    kind, path, args, cwd, pid, endpoint = argv[1:7]
    if kind not in ('remote', 'launch', 'attach', 'reconnect') or not path or '\x00' in path or '\x00' in cwd:
        raise ValueError('调试请求无效')
    if any(char in args for char in '\x00\n\r;&|><`$'):
        raise ValueError('启动参数包含不允许的 shell 控制符')
    parsed_args = args.split()
    parsed_pid = None
    if kind == 'attach':
        if not pid.isdigit() or int(pid) == 0:
            raise ValueError('PID 无效')
        parsed_pid = int(pid)
    if kind in ('remote', 'reconnect') and not endpoint:
        raise ValueError('调试端点为空')
    return dict(kind=kind, path=path, args=parsed_args, cwd=cwd or None, pid=parsed_pid, endpoint=endpoint)


def load_api():
    # 允许指定与本机 Python 匹配的 LLDB 模块目录。
    override = os.getenv('KUNA_LLDB_PYTHON')
    if override:
        sys.path.insert(0, override)
    elif not importlib.util.find_spec('lldb'):
        version = f'python{sys.version_info.major}.{sys.version_info.minor}'
        local = os.path.join(os.path.dirname(sys.argv[0]), 'kunaui-lldb', 'lib', version, 'site-packages')
        if os.path.isdir(local):
            sys.path.insert(0, local)
        else:
            path = subprocess.check_output(['lldb', '--no-lldbinit', '-P'], timeout=5, text=True)
            sys.path.insert(0, path.strip())
    import lldb
    return lldb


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
        self.target = debugger.CreateTarget(request['path'])
        if not self.target or self.target.GetNumModules() == 0:
            raise RuntimeError('无法载入本地目标文件')
        self.module = self.target.GetModuleAtIndex(0)
        error = api.SBError()
        kind = request['kind']
        if kind in ('remote', 'reconnect'):
            self.process = self.target.ConnectRemote(self.listener, 'connect://' + request['endpoint'], 'gdb-remote', error)
        elif kind == 'launch':
            argv = [request['path'], *request['args']]
            self.process = self.target.LaunchSimple(argv, None, request['cwd'], error)
        else:
            self.process = self.target.AttachToProcessWithID(self.listener, request['pid'], error)
        check(error)
        if not self.process:
            raise RuntimeError('无法启动、附加或连接调试目标')

    def address(self, addr):
        if not addr or addr.GetModule() != self.module:
            return None
        value = addr.GetFileAddress()
        return None if value == api.LLDB_INVALID_ADDRESS else value

    def breakpoint(self, action, va):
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
            if select.select([channel], [], [], 0.06)[0]:
                packet = channel.recv(1024)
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
    try:
        api = load_api()
        api.SBDebugger.Initialize()
    except (ImportError, AttributeError, OSError, subprocess.SubprocessError) as exc:
        send(state='failed', message='请安装匹配 Python 3 的 LLDB 或设置 KUNA_LLDB_PYTHON · ' + str(exc))
        return
    stopped = (api.eStateStopped, api.eStateCrashed, api.eStateSuspended)
    debugger = api.SBDebugger.Create(False)
    debugger.SetAsync(True)
    debugger.SkipLLDBInitFiles(True)
    debugger.SkipAppInitFiles(True)
    session = None
    try:
        session = Session(debugger, parse_request(sys.argv))
        session.run()
    finally:
        if session and session.process.GetState() in (*stopped, api.eStateRunning, api.eStateStepping):
            session.process.Detach()
        api.SBDebugger.Destroy(debugger)
        api.SBDebugger.Terminate()


try:
    main()
except (BrokenPipeError, ConnectionResetError):
    pass
except Exception as exc:
    send(state='failed', message=label(str(exc)))
