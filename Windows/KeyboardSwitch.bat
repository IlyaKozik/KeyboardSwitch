@echo off
setlocal
title KeyboardSwitch
set "KS_FILE=%~f0"
set "KS_MODE=%~1"
echo Starting KeyboardSwitch...
powershell.exe -NoLogo -NoProfile -Command "$ErrorActionPreference='Stop'; try { $source=[IO.File]::ReadAllText($env:KS_FILE); Add-Type -TypeDefinition $source.Substring($source.LastIndexOf('using System;')); if ($env:KS_MODE -eq '--test') { [CapsShortcuts]::Test() } elseif ($env:KS_MODE -eq '--check') { [CapsShortcuts]::Devices(0) } else { [CapsShortcuts]::Run() } } catch { Write-Host $_.Exception.ToString() -ForegroundColor Red; exit 1 }"
set "result=%errorlevel%"
if not "%result%"=="0" echo KeyboardSwitch stopped with error %result%.
if "%KS_MODE%"=="" pause
exit /b %result%

using System;
using System.Runtime.InteropServices;
using System.ComponentModel;
using Microsoft.Win32.SafeHandles;
using System.IO;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;

public static class CapsShortcuts {
    delegate IntPtr Proc(int code, IntPtr msg, IntPtr data);
    static readonly Proc callback = Hook;
    static bool held, waitingForCapsOff, capsPressed;
    static int pending;
    static Budget active;

    static bool[] consumed = new bool[3];
    static bool[] numberDown = new bool[3];
    const uint Print = 0x8001;
    static uint thread;
    [StructLayout(LayoutKind.Sequential)]
    struct Msg {
        public IntPtr hwnd;
        public uint message;
        public UIntPtr wParam;
        public IntPtr lParam;
        public uint time;
        public int x, y;
        public uint extra;
    }
    [DllImport("user32.dll", SetLastError=true)]
    static extern IntPtr SetWindowsHookEx(int type, Proc proc, IntPtr module, uint tid);
    [DllImport("user32.dll")] static extern bool UnhookWindowsHookEx(IntPtr hook);
    [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr hook,int code,IntPtr msg,IntPtr data);
    [DllImport("kernel32.dll")] static extern IntPtr GetModuleHandle(string name);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] static extern int GetMessage(out Msg msg,IntPtr hwnd,uint min,uint max);
    [DllImport("user32.dll")] static extern bool PostThreadMessage(uint tid,uint msg,UIntPtr w,IntPtr l);

    // Sample Windows' logical state just before a keyboard leaves. A physical
    // release on the next host may never reach this one.
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll")] static extern uint MapVirtualKey(uint key,uint mode);
    [DllImport("user32.dll",SetLastError=true)] static extern uint SendInput(uint count,Input[] inputs,int size);
    [StructLayout(LayoutKind.Sequential)]
    struct Input {
        public uint type;
        public KeyboardInput keyboard;
        // INPUT's union is sized for MOUSEINPUT on both x86 and x64.
        public uint padding1,padding2;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct KeyboardInput {
        public ushort key,scan;
        public uint flags,time;
        public UIntPtr extra;
    }
    static void ReleaseKeys() {
        var releases = new List<Input>();
        for (int key=8;key<255;key++) {
            // Use left/right modifiers instead of their duplicate generic codes.
            if ((key>=16 && key<=18) || key==20 || GetAsyncKeyState(key)>=0) continue;
            uint scan=MapVirtualKey((uint)key,4);
            var up=new KeyboardInput { key=(ushort)key, scan=(byte)scan,
                flags=(scan>>8)==0xE0 ? 3u : 2u };
            releases.Add(new Input { type=1, keyboard=up });
        }
        if (releases.Count>0 && SendInput((uint)releases.Count,releases.ToArray(),Marshal.SizeOf(typeof(Input)))!=releases.Count)
            Console.WriteLine("Windows could not release all held keys.");
    }

    // -1 passes through, 0 suppresses, 1..3 suppress and print.
    static int Handle(int key, bool down) {
        // Let Windows handle the first complete Caps Lock press if it was on.
        if (waitingForCapsOff) {
            if (key == 0x14) {
                if (down) capsPressed = true;
                else if (capsPressed) waitingForCapsOff = capsPressed = false;
            }
            return -1;
        }
        if (key == 0x14) { held = down; return 0; }
        int i = key - 0x31;
        if (i < 0 || i > 2) return -1;
        bool repeat = numberDown[i] && down;
        numberDown[i] = down;
        if (consumed[i]) {
            if (!down) consumed[i] = false;
            return 0;
        }
        // Never swallow the release of a digit that passed through before Caps.
        if (!held || !down || repeat) return -1;
        consumed[i] = true;
        return i+1;
    }
    static IntPtr Hook(int code,IntPtr msg,IntPtr data) {
        if (code == 0) {
            int result = Handle(Marshal.ReadInt32(data), (msg.ToInt32() & 1) == 0);
            if (result > 0) pending = result;
            if (pending != 0 && !held && Array.IndexOf(consumed, true) < 0) {
                PostThreadMessage(thread, Print, (UIntPtr)(uint)pending, IntPtr.Zero);
                pending = 0;
            }
            if (result >= 0) return new IntPtr(1);
        }
        return CallNextHookEx(IntPtr.Zero,code,msg,data);
    }
    static void Stop(object sender, ConsoleCancelEventArgs e) {
        e.Cancel = true;
        PostThreadMessage(thread, 0x12, UIntPtr.Zero, IntPtr.Zero);
    }
    // Windows HID interfaces. Only open Logitech Bluetooth vendor collections.
    [DllImport("cfgmgr32.dll", CharSet=CharSet.Unicode)]
    static extern int CM_Get_Device_Interface_List_SizeW(out uint size, ref Guid guid, string id, uint flags);
    [DllImport("cfgmgr32.dll", CharSet=CharSet.Unicode)]
    static extern int CM_Get_Device_Interface_ListW(ref Guid guid, string id, [Out] char[] list, uint size, uint flags);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern SafeFileHandle CreateFile(string path,uint access,uint share,IntPtr security,uint creation,uint flags,IntPtr template);
    [DllImport("kernel32.dll")] static extern bool CancelIoEx(SafeFileHandle file, IntPtr operation);
    [DllImport("hid.dll")] [return: MarshalAs(UnmanagedType.U1)] static extern bool HidD_GetAttributes(SafeFileHandle file, [In, Out] ushort[] attrs);
    [DllImport("hid.dll")] [return: MarshalAs(UnmanagedType.U1)] static extern bool HidD_GetPreparsedData(SafeFileHandle file,out IntPtr ptr);
    [DllImport("hid.dll")] [return: MarshalAs(UnmanagedType.U1)] static extern bool HidD_FreePreparsedData(IntPtr ptr);
    [DllImport("hid.dll")] static extern int HidP_GetCaps(IntPtr ptr,[Out] ushort[] caps);
    [DllImport("hid.dll")] [return: MarshalAs(UnmanagedType.U1)] static extern bool HidD_GetProductString(SafeFileHandle file, [Out] byte[] text,int bytes);

    static string[] Paths() {
        Guid guid = new Guid("4d1e55b2-f16f-11cf-88cb-001111000030");
        for (int attempt=0;attempt<3;attempt++) {
            uint size;
            if (CM_Get_Device_Interface_List_SizeW(out size, ref guid, null, 0)!=0) break;
            char[] chars = new char[size];
            if (CM_Get_Device_Interface_ListW(ref guid,null,chars,size,0)==0)
                return new string(chars).Split(new char[]{'\0'},StringSplitOptions.RemoveEmptyEntries);
        }
        throw new IOException("Unable to enumerate Windows HID devices.");
    }
    class Budget {
        readonly System.Diagnostics.Stopwatch clock=System.Diagnostics.Stopwatch.StartNew();
        readonly int limit;
        public volatile bool cancelled;
        readonly Budget parent;
        public Budget(int ms,Budget owner=null) { limit=ms; parent=owner; }
        public int Left { get { return cancelled || (parent!=null && parent.cancelled) ? 0 : Math.Max(0,limit-(int)clock.ElapsedMilliseconds); } }
        public void Check() {
            if (Left==0) throw new TimeoutException("Switch deadline reached.");
        }
        public bool WaitForSlot(int index) {
            int ms=index*500-(int)clock.ElapsedMilliseconds;
            if (ms<=0) return Left>0;
            if (Left<=ms) return false;
            Thread.Sleep(ms);
            return Left>0;
        }
    }
    class Endpoint {
        public string path, name;
        public int input, output, pid, feature;
        public bool keyboard;
        readonly Budget budget;
        public Endpoint(string value,Budget time) { path=value; budget=time; }
        // null means the path was unreadable and should be tried next scan.
        public virtual bool? Identify() {
            using (var handle=CreateFile(path,0,3,IntPtr.Zero,3,0,IntPtr.Zero)) {
                ushort[] attrs = {12,0,0,0,0,0};
                if (handle.IsInvalid || !HidD_GetAttributes(handle,attrs)) return null;
                if (attrs[2]!=0x046D) return false;
                pid=attrs[3];
                if ((pid & 0xF000)!=0xB000) return false;
                IntPtr ptr;
                if (!HidD_GetPreparsedData(handle,out ptr)) return null;
                ushort[] caps=new ushort[32];
                try { if (HidP_GetCaps(ptr,caps)<0) return null; }
                finally { HidD_FreePreparsedData(ptr); }
                if (caps[1]!=0xFF43 && caps[1]!=0xFF00) return false;
                input=caps[2]; output=caps[3];
                if (input<20 || output<20) return false;
                byte[] text=new byte[512];
                string product=HidD_GetProductString(handle,text,text.Length)
                    ? System.Text.Encoding.Unicode.GetString(text).Split('\0')[0].Trim() : "";
                if (String.IsNullOrWhiteSpace(product.Trim('?'))) product="Logitech";
                uint id=2166136261;
                foreach (char c in path.ToUpperInvariant()) id=unchecked((id^c)*16777619);
                name=String.Format("{0} [{1:X4}/{2:X8}]",product,pid,id);
                return true;
            }
        }
        FileStream Open() {
            budget.Check();
            var handle=CreateFile(path,0xC0000000,3,IntPtr.Zero,3,0x40000000,IntPtr.Zero);
            if (handle.IsInvalid) throw new Win32Exception();
            return new FileStream(handle,FileAccess.ReadWrite,1,true);
        }
        void Wait(FileStream file,IAsyncResult job,int ms) {
            if (!job.AsyncWaitHandle.WaitOne(Math.Min(ms,budget.Left))) {
                CancelIoEx(file.SafeFileHandle,IntPtr.Zero);
                throw new TimeoutException("No HID++ response. Wake the device and retry.");
            }
        }
        byte[] Send(FileStream file,int index,int fn,int a,int b,bool reply) {
            byte[] data=Packet(output,index,fn,a,b);
            budget.Check();
            var write=file.BeginWrite(data,0,output,null,null);
            Wait(file,write,400);
            file.EndWrite(write);
            if (!reply) return null;
            var clock=System.Diagnostics.Stopwatch.StartNew();
            while (clock.ElapsedMilliseconds<250) {
                budget.Check();
                byte[] buf=new byte[input];
                var read=file.BeginRead(buf,0,input,null,null);
                Wait(file,read,Math.Max(1,250-(int)clock.ElapsedMilliseconds));
                if (file.EndRead(read)<6) continue;
                if ((buf[0]!=17 && buf[0]!=16) || (buf[1]!=255 && buf[1]!=0)) continue;
                if (buf[2]==index && buf[3]==data[3]) return buf;
                if (buf[2]==255 && buf[3]==index && buf[4]==data[3])
                    throw new InvalidDataException("HID++ error "+buf[5]);
            }
            throw new TimeoutException("Device did not respond.");
        }
        public virtual void Discover(bool checkOnly,bool keyboardStage) {
            bool knownKeyboard=pid==0xB377 || pid==0xB342 || pid==0xB362 || name.ToUpperInvariant().Contains("K380");
            bool known=pid==0xB036 || knownKeyboard;
            keyboard=knownKeyboard;
            if (known && !checkOnly && keyboard!=keyboardStage) return;
            using (var file=Open()) {
                if (!known) {
                    int info=Send(file,0,0,0,5,true)[4];
                    if (info==0) throw new NotSupportedException("Device type unavailable.");
                    int type=Send(file,info,2,0,0,true)[4];
                    if (type!=0 && type!=3) throw new NotSupportedException("Unsupported device type.");
                    keyboard=type==0;
                }
                if (!checkOnly && keyboard!=keyboardStage) return;
                feature=Send(file,0,0,0x18,0x14,true)[4];
                if (feature==0) throw new NotSupportedException("Easy-Switch unavailable.");
                if (!checkOnly) return;
                Console.WriteLine("{0} {1}: channel {2}",name,keyboard?"keyboard":"mouse",ReadChannel(file));
            }
        }
        int ReadChannel(FileStream file) {
            byte[] state=Send(file,feature,0,0,0,true);
            int current=state[5]+1;
            if (current>state[4] || state[4]>3) throw new NotSupportedException("Invalid channel.");
            return current;
        }
        public virtual int Channel() {
            using (var file=Open()) return ReadChannel(file);
        }
        public virtual void ReleaseHeld() { ReleaseKeys(); }
        public virtual void Change(int target,bool first) {
            using (var file=Open()) {
                budget.Check();
                if (keyboard && first) ReleaseHeld();
                Send(file,feature,1,target-1,0,false);
            }
            Console.WriteLine("{0}: requested channel {1}",name,target);
        }
        public bool? Process(int target,bool keyboardStage,int firstSlot=0) {
            bool ready=false, sent=false;
            for (int i=firstSlot; i<4 && budget.WaitForSlot(i); i++) {
                try {
                    // Cache only for this path and shortcut. The check command stays read-only.
                    if (!ready) {
                        Discover(target==0,keyboardStage);
                        if (target==0) return true;
                        if (keyboard!=keyboardStage) return null;
                        ready=true;
                    }
                    budget.Check();
                    Change(target,!sent);
                    sent=true;
                    if (keyboardStage) {
                        // Allow the keyboard to leave before querying the old host.
                        Thread.Sleep(Math.Min(100,budget.Left));
                        try {
                            if (budget.Left==0) return false;
                            if (Channel()!=target) continue;
                            Console.WriteLine("{0}: confirmed channel {1}",name,target);
                            return true;
                        } catch (Exception ex) {
                            // Only a transport failure AFTER a completed write can imply departure.
                            var win=ex as Win32Exception;
                            bool gone=win!=null && (win.NativeErrorCode==2 || win.NativeErrorCode==1167);
                            if (!(ex is TimeoutException || ex is IOException || gone) ||
                                ex is InvalidDataException || budget.Left==0) throw;
                            Console.WriteLine("{0}: no reply after write. Assuming keyboard switched.",name);
                            return true;
                        } finally {
                            if (budget.Left>0) ReleaseHeld();
                        }
                    }
                } catch (NotSupportedException ex) {
                    Console.WriteLine("{0}: {1}",name,ex.Message);
                    break;
                } catch (Exception ex) {
                    if (budget.cancelled) break;
                    Console.WriteLine("{0}: attempt {1}/4: {2}",name,i+1,ex.Message);
                }
            }
            return keyboardStage ? false : sent;
        }
    }
    static byte[] Packet(int length,int index,int fn,int a,int b) {
        byte[] data=new byte[length];
        data[0]=17; data[1]=255; data[2]=(byte)index; data[3]=(byte)(fn*16+11);
        data[4]=(byte)a; data[5]=(byte)b;
        return data;
    }
    static bool Claim(Endpoint dev,HashSet<string> seen) {
        if (seen.Contains(dev.path)) return false;
        bool? supported=dev.Identify();
        if (supported.HasValue) seen.Add(dev.path);
        return supported==true;
    }
    static bool Scan(int target,Budget budget,bool keyboardStage) {
        var jobs=new List<Task<bool?>>();
        var seen=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        for (int i=0; i<(target==0 ? 1 : 4) && budget.WaitForSlot(i); i++) {
            int slot=i;
            string[] paths;
            try { paths=Paths(); }
            catch (IOException ex) {
                if (target==0) throw;
                Console.WriteLine(ex.Message);
                continue;
            }
            if(target==0) Console.WriteLine("Windows HID interfaces: "+paths.Length);
            foreach (string path in paths) {
                if (budget.Left==0) return false;
                var dev=new Endpoint(path,budget);
                try {
                    if (!Claim(dev,seen)) continue;
                    jobs.Add(Task.Factory.StartNew(()=>dev.Process(target,keyboardStage,slot),CancellationToken.None,
                        TaskCreationOptions.LongRunning,TaskScheduler.Default));
                } catch (Exception ex) { Console.WriteLine("{0}: {1}",dev.name,ex.Message); }
            }
        }
        Task.WaitAll(jobs.ToArray());
        return jobs.Exists(job=>job.Result==true) &&
            (!keyboardStage || !jobs.Exists(job=>job.Result==false));
    }
    public static void Devices(int target) {
        RunScan(target,new Budget(target==0 ? 5000 : 2000));
    }
    static bool Stage(int target,Budget budget,bool keyboardStage) {
        if (budget.Left==0) return false;
        var scan=Task.Factory.StartNew(()=>Scan(target,budget,keyboardStage),CancellationToken.None,
            TaskCreationOptions.LongRunning,TaskScheduler.Default);
        return scan.Wait(budget.Left) && scan.Result;
    }
    static void RunScan(int target,Budget budget) {
        if (target==0) {
            if (!Stage(0,budget,false)) Console.WriteLine("No compatible device responded.");
            return;
        }
        if (!Stage(target,budget,true)) {
            if (!budget.cancelled) Console.WriteLine("Keyboard switch unconfirmed. Mouse left in place.");
            return;
        }
        if (budget.cancelled) return;
        Console.WriteLine("Keyboard stage complete. Switching mice.");
        if (!Stage(target,new Budget(2000,budget),false) && !budget.cancelled)
            Console.WriteLine("No mouse accepted the switch request.");
    }
    static Budget ReplaceRequest() {
        if (active!=null) active.cancelled=true;
        return active=new Budget(2000);
    }
    static void Switch(int channel) {
        var budget=ReplaceRequest();
        ThreadPool.QueueUserWorkItem(delegate(object state) {
            try {
                if (budget.cancelled) return;
                Console.WriteLine("Requesting channel " + channel);
                RunScan(channel,budget);
            } catch (Exception ex) { Console.WriteLine(ex.Message); }
        });
    }
    public static void Run() {
        waitingForCapsOff = Console.CapsLock;
        capsPressed = false;
        thread = GetCurrentThreadId();
        IntPtr hook = SetWindowsHookEx(13,callback,GetModuleHandle(null),0);
        if (hook == IntPtr.Zero) throw new Win32Exception();
        try {
            Console.CancelKeyPress += Stop;
            if (Environment.GetEnvironmentVariable("KS_MODE")=="--smoke") {
                System.Threading.ThreadPool.QueueUserWorkItem(delegate(object state) {
                    System.Threading.Thread.Sleep(300);
                    PostThreadMessage(thread,0x12,UIntPtr.Zero,IntPtr.Zero);
                });
            }
            if (waitingForCapsOff)
                Console.WriteLine("Caps Lock is on. Press and release Caps Lock once to turn it off and enable shortcuts.");
            Console.WriteLine("Hold Caps Lock and press 1, 2 or 3. Ctrl+C stops listening.");
            Msg msg;
            while (GetMessage(out msg,IntPtr.Zero,0,0)>0) {
                if (msg.message==Print) Switch((int)msg.wParam.ToUInt32());
            }
        } finally {
            if (active!=null) active.cancelled=true;
            UnhookWindowsHookEx(hook);
            Console.CancelKeyPress -= Stop;
        }
    }
    class Fake : Endpoint {
        public int probes,writes,failures,writeFailures,identifications;
        public override bool? Identify() {
            if (++identifications==1) return null;
            return true;
        }
        public int firstWrites,reported,releases;
        public override void ReleaseHeld() { releases++; }
        public override int Channel() {
            if (reported<0) throw new InvalidDataException("Rejected");
            if (reported==0) throw new TimeoutException("No channel reply");
            return reported;
        }
        public Fake(Budget time) : base("test",time) { name="Test device"; }
        public override void Discover(bool checkOnly,bool keyboardStage) {
            if (++probes<=failures) throw new TimeoutException("Simulated timeout");
        }
        public override void Change(int target,bool first) {
            if (++writes<=writeFailures) throw new IOException("Simulated write failure");
            if (first) firstWrites++;
        }
    }
    public static void Test() {
        waitingForCapsOff = true;
        if (Handle(20,false)!=-1 || !waitingForCapsOff || Handle(20,true)!=-1 ||
            Handle(49,true)!=-1 || Handle(49,false)!=-1 || Handle(20,false)!=-1 ||
            waitingForCapsOff || held) throw new Exception("Caps Lock startup test failed.");
        for (int i=1;i<=3;i++) {
            int k=48+i;
            byte[] data=Packet(20,7,1,i-1,0);
            if(data[0]!=17 || data[1]!=255 || data[2]!=7 || data[3]!=27 || data[4]!=i-1)
                throw new Exception("Channel packet test failed.");
            if (Handle(k,true)!=-1 || Handle(k,false)!=-1 || Handle(20,true)!=0 ||
                Handle(52,true)!=-1 || Handle(k,true)!=i || Handle(k,true)!=0 ||
                Handle(20,false)!=0 || Handle(k,false)!=0 || Handle(k,true)!=-1 ||
                Handle(k,false)!=-1) throw new Exception("Shortcut test failed");
        }
        if (Handle(49,true)!=-1 || Handle(20,true)!=0 || Handle(49,true)!=-1 ||
            Handle(162,true)!=-1 || Handle(65,true)!=-1 || Handle(50,true)!=2 ||
            Handle(50,false)!=0 || Handle(20,false)!=0 || Handle(49,false)!=-1 ||
            Handle(65,false)!=-1 || Handle(162,false)!=-1)
            throw new Exception("Held key or number repeat test failed.");
        var old=ReplaceRequest();
        var latest=ReplaceRequest();
        if (old.Left!=0 || latest.Left==0) throw new Exception("Cancellation failed.");
        if (Marshal.SizeOf(typeof(Input))!=(IntPtr.Size==8 ? 40 : 28))
            throw new Exception("Invalid INPUT size.");
        Console.WriteLine("Shortcut tests passed.");
        Console.WriteLine("Simulating failures (no hardware writes)...");
        var seen=new HashSet<string>();
        var waking=new Fake(new Budget(2000));
        if (Claim(waking,seen) || !Claim(waking,seen) || Claim(waking,seen) || waking.identifications!=2)
            throw new Exception("Transient identification or duplicate scan failed.");
        var shared=new Budget(2000);
        var keyboard=new Fake(shared){keyboard=true,reported=1};
        var wrong=new Fake(shared){keyboard=true,reported=2};
        var silent=new Fake(shared){keyboard=true};
        var failed=new Fake(shared){keyboard=true,writeFailures=4};
        var rejected=new Fake(shared){keyboard=true,reported=-1};
        var mouse=new Fake(shared);
        var retry=new Fake(shared){failures=1};
        var write=new Fake(shared){writeFailures=1};
        var late=new Fake(shared);
        if (mouse.Process(1,true)!=null || keyboard.Process(1,false)!=null || mouse.writes+keyboard.writes!=0)
            throw new Exception("Wrong device stage.");
        if (keyboard.Process(1,true)!=true || keyboard.writes!=1) throw new Exception("Confirmation failed.");
        Parallel.Invoke(()=>{if(wrong.Process(1,true)!=false) throw new Exception("Wrong channel accepted.");},
                        ()=>{if(silent.Process(1,true)!=true) throw new Exception("Departure not accepted.");},
                        ()=>{if(failed.Process(1,true)!=false) throw new Exception("Failed write accepted.");},
                        ()=>{if(rejected.Process(1,true)!=false) throw new Exception("Rejection accepted.");},
                        ()=>mouse.Process(1,false),()=>retry.Process(2,false),
                        ()=>write.Process(3,false),()=>late.Process(2,false,3));
        if (silent.writes!=1 || silent.releases!=1 || keyboard.releases!=1 || mouse.releases!=0)
            throw new Exception("Post-switch release failed.");
        foreach (var dev in new Fake[]{wrong,rejected,mouse,write})
            if (dev.writes!=4 || dev.firstWrites!=1) throw new Exception("Expected four attempts.");
        if (retry.writes!=3 || retry.probes!=2 || late.writes!=1)
            throw new Exception("Remaining slots after discovery failed.");
        var check=new Fake(new Budget(2000));
        check.Process(0,false);
        if (check.probes!=1 || check.writes!=0) throw new Exception("Check must be read-only.");
        var cancelled=new Fake(new Budget(2000,old));
        cancelled.Process(1,false);
        if (cancelled.writes!=0) throw new Exception("Cancelled request wrote to device.");
        var expired=new Fake(new Budget(0));
        expired.Process(2,false);
        if (expired.probes!=0 || expired.writes!=0) throw new Exception("Deadline ignored.");
        Console.WriteLine("Retry and deadline tests passed.");
    }
}
