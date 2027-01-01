/*
java -jar asm-compiler.jar ProjectTests_F6P6.asm <out_dir> ProjectTests_F6P6.wia
Preemptive multitasking test for STM32G030F6P6 (TSSOP20, 32 KB flash, 8 KB RAM).
I/O map - as in STM32G030F6P6_1.xml:
  DI_0..DI_2 = PA5 PA6 PA7 (GPIOA->IDR), DO_0..DO_3 = PA8 PA11 PA12 PB6, AI0..AI2 = PA0 PA1 PB7 (EXTFN 33..35).
  PA4 (hardware LED) and PA14 (hardware button) belong to firmware and are not used in PLC logic.
  DO_4, DO_5 are virtual outputs (no physical pins): toggled by tasks E and F, visible only in UART output.
Preemption: no task yields control voluntarily (no MODE 3, no period wait) - all 6 tasks
run in infinite loops and are switched solely by the timer (time slice in R31).
The kernel (everything before the redrobmarg label: scheduler, IO_Scan_, checks) is non-preemptible.
The binary image size must not exceed 8160 bytes (image area on F6P6 is four 2 KB pages minus a 32-byte header).


*/
.Preprocessor
    #define CONTEXT_SWITCH_MSEC 2
    #define READ_PIN(pin_name, shift_val)  MOV R4 R3; SHRI R4 0 shift_val; ANDI R4 0 1; SDBI R4 system.emodule_.pin_name
    #define WRITE_PIN(pin_name, shift_val) LDBI R14 system.emodule_.pin_name; ANDI R14 0 1; SHLI R14 0 shift_val; OR R15 R14 R15
    /* Toggle output no more than once every ms milliseconds (timestamp stored in thread.lastToggle[off/4]). Clobbers R1-R6.
       The task does not wait: between toggles it stays busy doing work and is preempted by the timer. */
    #define TOGGLE_EVERY(off, ms, pin_name) LDRI R1 system.AddrTime; LDPHY R1 R1; ADDRL R2 @SymbolAddress(thread.lastToggle); LDR R3 R2 off; SUB R4 R1 R3; MOVI R5 ms; JGEQ R5 R4 5; SDR R2 R1 off; LDBI R6 system.emodule_.pin_name; RBIT R6 0; SDBI R6 system.emodule_.pin_name
    #define REGISTER_TASK(isactive,period, label)  MOVI R0 isactive; MOVI R13 period; ADDRL CNXT @LabelAddress(label); CALL AddTask
    #define INC_COMPLTIME(offset)         ADDRL R6 @SymbolAddress(thread.compltimes); LDR R5 R6 offset; ADDI R5 1; SDR R6 R5 offset

    /* ---------- stack and preemption parameters ---------- */
    #define STACK_SIZE        160       /* stack bytes per task (was 128). Measured: F/G use up to 96 (+8 check frame); cannot increase with 8 tasks due to RAM limit */
    #define STACK_CANARY      99        /* canary value placed at the lowest word of a task stack */
    #define NTASKS            7         /* total tasks: IO_Scan_ + TaskA..TaskF */
    #define SLICE_LIMIT_MS    50        /* time slice longer than this = preemption is not working */

    /* ---------- error codes (diag.Code) ---------- */
    #define ERR_ITEM          1         /* thread.Item does not match the running task ID              Got=Item        Exp=expected */
    #define ERR_FLOW          2         /* execution step order violated (calls/returns)               Got=R14         Exp=step     */
    #define ERR_REGS          3         /* pattern register R13 corrupted (register loss on preempt)   Got=R13         Exp=pattern  */
    #define ERR_BAL           4         /* SP on function exit does not match PUSH/POP count           Got=SP          Exp=expected */
    #define ERR_BASE          5         /* at iteration start SP/FP != task stack top                  Got=SP|FP       Exp=base     */
    #define ERR_STACK_HIGH    6         /* SP is above the top of the task stack                       Got=SP          Exp=base     */
    #define ERR_STACK_LOW     7         /* stack overflow: SP reached the canary or below              Got=SP          Exp=lo+4     */
    #define ERR_FP            8         /* FP outside [SP, base]                                       Got=FP          Exp=bounds   */
    #define ERR_CANARY        9         /* stack canary overwritten                                    Got=value       Exp=99       */
    #define ERR_CTX_SP_LOW   10         /* saved context SP below allowed range                        Got=SP          Exp=lo+4     */
    #define ERR_CTX_SP_HIGH  11         /* saved context SP above base                                 Got=SP          Exp=base     */
    #define ERR_CTX_FP       12         /* saved context FP outside [SP, base]                         Got=FP          Exp=bounds   */
    #define ERR_CTX_PC       13         /* saved context PC not in code area or unaligned              Got=PC                       */
    #define ERR_PREEMPT      14         /* preemption occurred inside kernel (PC <= redrobmarg)        Got=PC          Exp=redrobmarg*/
    #define ERR_SLICE        15         /* (unused: time slice overruns are only counted in diag.SliceOver) */
    #define ERR_ARG          16         /* stack argument corrupted (checks at start of FuncX1..)      Got=diff                     */
    #define ERR_SELF         17         /* self-test after AddTask: invalid stack/context layout       Got/Exp depend on step       */

    /* ---------- runtime checks ---------- */
    /* Running task == thread.Item (clobbers R0,R1) */
    #define CHECK_TASK_ITEM(id)    LDRI R0 thread.Item; MOVI R1 id; JNEQL R0 R1 FailItem
    /* Caller's stack is within its task bounds + canary intact + track max usage (clobbers R0-R6).
       CheckStack reads caller's FP from CALL frame: [FP+0] (frame stores bytes big-endian, like PUSH/POP - read via standard LDR) */
    #define CHECK_STACK            CALL CheckStack;
    /* At iteration start SP == FP == task stack top = tasks[Item] - sizeof(Thread) (clobbers R0,R1) */
    #define CHECK_BASE             LDRI R0 thread.Item; MULI R0 4; ADDRL R1 @SymbolAddress(thread.tasks); ADD R0 R0 R1; LDR R0 R0 0; SUBI R0 @size(Thread); MOV R1 SP; JNEQL R1 R0 FailBase; MOV R1 FP; JNEQL R1 R0 FailBase
    /* Pattern in R13 + step counter in R14. Verify preemption preserves registers (clobbers R0) */
    #define PATTERN_SET(id)        MOVI R13 id; MULI R13 4660; ADDI R13 21845; MOVI R14 0
    #define PATTERN_CHECK(id)      MOVI R0 id; MULI R0 4660; ADDI R0 21845; JNEQL R13 R0 FailRegs
    /* n-th execution flow step: R14 must equal n, then R14 = n+1 (clobbers R0) */
    #define FLOW(n)                MOVI R0 n; JNEQL R14 R0 FailFlow; ADDI R14 1
    /* Stack balance before RET: SP == FP - n, where n = 4*(PUSH-POP) inside function (clobbers R0,R1) */
    #define CHECK_FRAME(n)         MOV R0 SP; MOV R1 FP; SUBI R1 n; JNEQL R0 R1 FailBal
.EndPreprocessor


.DataSection
.Types

StackMap typedef{
  R:     dword[16];
  Size:      dword;
}

Thread typedef{
  Priority:     dword;
  IsActive:     dword;
  Stack:     StackMap;
  Time:         dword;
  Period:       dword;
}

TasksManager typedef{
    tasks:               pointer[8];
    Item:                     dword;
    CurrentContext:           dword;
    TaskCount:                dword;
    compltimes:            dword[8];
    lastToggle:            dword[8];      /* timestamp (ms) of last DO_n output toggle (n = index) */
    stackmax:              dword[8];      /* maximum stack used by task, bytes (measured by CheckStack) */
}

Diag typedef{
    Code:           dword;      /* first error code (0 = no errors), see ERR_* */
    Task:           dword;      /* task index (thread.Item) at the moment of error */
    Got:            dword;      /* actual value observed */
    Exp:            dword;      /* expected value */
    AtSP:           dword;      /* SP at the moment of error */
    AtFP:           dword;      /* FP at the moment of error */
    Preempt:        dword;      /* preemption count (SaveContext) */
    Switch:         dword;      /* task launch count by scheduler */
    SliceStart:     dword;      /* timestamp (ms) of last task launch */
    SliceMax:       dword;      /* maximum time slice, ms */
    SliceOver:      dword;      /* count of time slices exceeding SLICE_LIMIT_MS (not an error: see SaveContext comment) */
    LastPrint:      dword;      /* timestamp of last MSG_DIAG output */
}

EModule_ typedef
{
  IsInterrupt:    byte;
  Ptr8t:          byte;
  IsPwr:          byte;
  Rwt:            byte;
  Rdy_:           byte;
  Piw:            byte;
  DI_0:           byte;
  DI_1:           byte;
  DI_2:           byte;
  DI_3:           byte;
  DI_4:           byte;
  DI_5:           byte;
  DI_6:           byte;
  DI_7:           byte;
  DI_8:           byte;
  DI_9:           byte;
  DI_10:          byte;
  DI_11:          byte;
  DI_12:          byte;
  DI_13:          byte;
  DI_14:          byte; 
  DI_15:          byte;
  AI0:           dword;
  AI1:           dword;
  AI2:           dword;
  AI3:           dword;
  AI4:           dword;
  AI5:           dword;
  DO_0:           byte;
  DO_1:           byte;
  DO_2:           byte;
  DO_3:           byte;
  DO_4:           byte;
  DO_5:           byte;
  DO_6:           byte;
}

System typedef
{
  ID:                  word;
  IO_phy:           pointer;
  IN_phy:           pointer;
  IOA_phy:          pointer;
  INA_phy:          pointer;
  IOB_phy:          pointer;
  INB_phy:          pointer;
  Interrupt:          dword;
  IP:               byte[4];
  Status:              byte;
  IsActive:            byte;
  emodule_:        EModule_;
  Time:               dword;
  AddrTime:           dword;
}

TG_16proj typedef
{
    NameProcess:     byte[32];
    StartProg:           byte;
    StopExtSrc:          byte;
    CallBackCode:  byte[2][3];
    MSG_IO:         byte[520];      /* buffer for MSG_IO text; was 680: image must fit within 8160 bytes (F6P6) */
    MSG_TIME:        byte[72];
    MSG_DIAG:       byte[336];
    MSG_FAULT:      byte[120];
    MSG_BOOT:        byte[48];
}

.EndTypes

.Declaration
 thread:                     TasksManager;
 diag:                       Diag;
 system:                           System; 

 /* Physical port register addresses for STM32G030F6P6 (as in STM32G030F6P6_1.xml) */
 system.IOA_phy    =           0x50000014;
 system.INA_phy    =           0x50000010;
 system.IOB_phy    =           0x50000414;
 system.INB_phy    =           0x50000410;

 tproj:                         TG_16proj;

 tproj.NameProcess = "%s Task A. Parameters";

 tproj.MSG_IO="%clear_   %s Ports State: \n
\n Task IO Update.               Times: %d(thread.compltimes[0])  \n
\n DI: PA5 %b(system.emodule_.DI_0)  PA6 %b(system.emodule_.DI_1)  PA7 %b(system.emodule_.DI_2)   AI: %d(aiv0) %d(aiv1) %d(aiv2)  \n
\n DO_0 (PA8)  %b(system.emodule_.DO_0)   Times: %d(thread.compltimes[1])  \n
\n DO_1 (PA11) %b(system.emodule_.DO_1)   Times: %d(thread.compltimes[2])  \n
\n DO_2 (PA12) %b(system.emodule_.DO_2)   Times: %d(thread.compltimes[3])  \n
\n DO_3 (PB6)  %b(system.emodule_.DO_3)   Times: %d(thread.compltimes[4])  \n
\n DO_4 (virt) %b(system.emodule_.DO_4)   Times: %d(thread.compltimes[5])  \n
\n DO_5 (virt) %b(system.emodule_.DO_5)   Times: %d(thread.compltimes[6])  \n
\n \n ";
 
 tproj.MSG_BOOT = "%s BOOT OK  tasks=%d(thread.TaskCount) \n";

 tproj.MSG_FAULT = "%s FAULT code=%d(diag.Code) task=%d(diag.Task) got=%d(diag.Got) exp=%d(diag.Exp) SP=%d(diag.AtSP) FP=%d(diag.AtFP) \n";

 tproj.MSG_DIAG = "%s DIAG code=%d(diag.Code) switch=%d(diag.Switch) preempt=%d(diag.Preempt) slice_max_ms=%d(diag.SliceMax) over=%d(diag.SliceOver) \n Stack max used: %d(thread.stackmax[0]) %d(thread.stackmax[1]) %d(thread.stackmax[2]) %d(thread.stackmax[3]) %d(thread.stackmax[4]) %d(thread.stackmax[5]) %d(thread.stackmax[6]) %d(thread.stackmax[7]) \n";

 tproj.MSG_TIME = "%s  Task: %d(thread.Item)  LastTime: %d(R0)  CurrentTime: %d(R1)  \n ";

count32:       dword;
locconst:      dword;
savvr:         dword;
aiv0:          dword;      /* copies of AI0..AI2 for printing: %d(addr<=124) prints a REGISTER, while system.emodule_.AI0 is at address 58 */
aiv1:          dword;
aiv2:          dword;
endmark:       dword;      /* declared last: marks end of data section, task stacks must not grow below it */

system.Interrupt  =100;
system.emodule_.Ptr8t=1;

.EndDeclaration
.EndDataSection


.Program
/* Entry point, read context flags */
RWCNTX RDCD                             R0;

/* Depending on flag - save context, invoke scheduler, or initialize system if no flags are set. */
JISBIT R0 0                    Taskmanager;
JISBIT R0 1                    SaveContext;
CALL InitialManager;
JMPI Taskmanager;
NOP 0;

/* Preemption (or MODE 3): task context is saved to memory, validated, and scheduler searches for the next task. */
SaveContext:
/* Context can only be saved if a task is already running: otherwise CurrentContext == 0 and context
   (64 bytes) would be written at address 0, overwriting program data. */
LDRI    R0                  thread.CurrentContext;
JTRUE   R0                            SaveCtxSet;
MOVI    R5                                    0;
MOVI    R6                                    0;
MOVI    R7                           ERR_PREEMPT;
JMPI                                         Fault;
SaveCtxSet:
RWCNTX     WRITE                thread.CurrentContext;
RWCNTX     WRCD                                    2;

/* preemption statistics */
LDRI    R0                        diag.Preempt;
ADDI    R0                                   1;
SDRI    R0                        diag.Preempt;

/* saved context: stack canary, SP, FP, PC */
LDRI    R3                  thread.CurrentContext;
CALL    VerifyFrame;

/* Only task code may be preempted: saved PC must be above redrobmarg
   (IO_Scan_ in the kernel is non-preemptible and never reaches here). */
LDR     R0         R3   @SymbolAddress(PC);
ADDRL   R1               @LabelAddress(redrobmarg);
JGRE    R0         R1                  SavePcOk;
MOV     R5                                    R0;
MOV     R6                                    R1;
MOVI    R7                           ERR_PREEMPT;
JMPI                                         Fault;
SavePcOk:

/* time slice duration: from task launch to context save */
LDRI    R1                   system.AddrTime;
LDPHY   R1         R1;
LDRI    R0                    diag.SliceStart;
SUB     R2         R1                      R0;
LDRI    R0                      diag.SliceMax;
JGEQ    R0         R2                  SliceMaxOk;
SDRI    R2                      diag.SliceMax;
SliceMaxOk:
/* Time slice is measured by wall-clock time, while timer preemption is blocked when the VM services UART
   (cpu.State = MODEUARTRX: receiving IDE frame and blocking transmission at 19200 baud). Therefore, on hardware
   with IDE connected, a slice may legitimately stretch to hundreds of ms - this is NOT a preemption failure,
   so the VM is not halted here: we only increment (diag.SliceOver) and record the maximum (diag.SliceMax). */
MOVI    R0                      SLICE_LIMIT_MS;
JGEQ    R0         R2                  SliceOk;
LDRI    R0                      diag.SliceOver;
ADDI    R0                                   1;
SDRI    R0                      diag.SliceOver;
SliceOk:
JMPI                                      Taskmanager;
NOP 0;


InitialManager:
/* R28 - at VM startup holds the physical address of the timer variable. */
MOV   R0                                 R28;
SDRI  R0                     system.AddrTime;
/* R31 - The time quantum for a task, after which SysTick resets the counter to 0 while saving the registers to the shadow core. */
MOVI  R31               CONTEXT_SWITCH_MSEC;

/* Label redrobmarg serves as the kernel or critical code boundary. */
ADDRL R0           @LabelAddress(redrobmarg);
MOV   R29                                 R0;

/* Next, R28 tracks the stack pointer level which decreases as each task is added.
   The first 64 bytes below SP are occupied by initialization CALL frames - task structures must not overwrite them. */
MOV   R28                                  SP;
SUBI  R28                                  64;
MOVI  R0                                   0;
SDRI  R0                    thread.TaskCount;


REGISTER_TASK(1,0,    IO_Scan_)
REGISTER_TASK(1,0,    TaskA)
REGISTER_TASK(1,0,    TaskB)
REGISTER_TASK(1,0,    TaskC)
REGISTER_TASK(1,0,    TaskD)
REGISTER_TASK(1,0,    TaskE)
REGISTER_TASK(1,0,    TaskF)

LDRI    R0                   thread.TaskCount;
SDRI    R0                        thread.Item;

InitIO:
/* self-test of stack layout and initial contexts, then send UART message */
CALL    SelfTest;
ADDRL   R0       @SymbolAddress(tproj.MSG_BOOT);
EXTFN   R0          R0          R0          32;
RET;
NOP 0;


AddTask:
LDRI    R7                       thread.TaskCount;
MULI    R7                                      4;
ADDRL   R6           @SymbolAddress(thread.tasks);
ADD     R7         R7                          R6;
SDR     R7                                    R28;

PUSH                                          R28;
SUBI    R28                         @size(Thread);

SDR     R28  R0   @SymbolAddress(Thread.IsActive);
SDR     R28  R13    @SymbolAddress(Thread.Period);
LDRI    R1                        system.AddrTime; 
LDPHY   R1   R1                                 ;
SDR     R28  R1       @SymbolAddress(Thread.Time);

ADDI    R28      @SymbolAddress(Thread.Stack.R);
SDR     R28      CNXT        @SymbolAddress(PC);
SDR     R28      CNXT      @SymbolAddress(CNXT);
POP     R7;
SUBI    R7                        @size(Thread);
SDR     R28      R7          @SymbolAddress(FP);
SDR     R28      R7          @SymbolAddress(LP);
SDR     R28      R7          @SymbolAddress(SP);
LDRI    R15                    thread.TaskCount;
ADDI    R15                                   1;
SDRI    R15                    thread.TaskCount;                              
SUBI    R7                           STACK_SIZE;
MOV     R28                                  R7;
MOVI    R20                        STACK_CANARY;
SDR    R28                                  R20;
RET;


Taskmanager:
CALL                                              ItemsUp;
LDRI     CNXT                                 thread.Item;
MULI     CNXT                                           4;
ADDRL    R13                 @SymbolAddress(thread.tasks);
ADD      CNXT                R13                     CNXT;
LDR      R15                                         CNXT;
MOV      CNXT                                         R15;
SUBI     R15                                @size(Thread);

LDR      R2          R15  @SymbolAddress(Thread.IsActive);
JFLSE    R2                                   Taskmanager;
LDR      R2          R15    @SymbolAddress(Thread.Period);
JFLSE    R2                                            7; 

LDR      R0          R15      @SymbolAddress(Thread.Time);
LDRI     R1                               system.AddrTime; 
LDPHY    R1          R1                                 ;

SUB      R0          R1                                R0;
JGEQ     R2          R0                       Taskmanager;
SDR      R15         R1       @SymbolAddress(Thread.Time);

ADDI     R15               @SymbolAddress(Thread.Stack.R);
SDRI     R15                        thread.CurrentContext;

/* task launch: switch counter, slice start timestamp, verify context before loading registers */
LDRI     R0                                   diag.Switch;
ADDI     R0                                              1;
SDRI     R0                                   diag.Switch;
LDRI     R1                               system.AddrTime; 
LDPHY    R1          R1                                 ;
SDRI     R1                               diag.SliceStart;
MOV      R3                                           R15;
CALL                                          VerifyFrame;

RWCNTX   READ                       thread.CurrentContext;

NOP 0;


ItemsUp:
LDRI     R4                      thread.Item;
LDRI     R5                 thread.TaskCount;
SUBI     R5                                1;
JGEQ     R4          R5                    4;
ADDI     R4                                1;
SDRI     R4                      thread.Item;
RET;
MOVI     R4                                0;
SDRI     R4                      thread.Item;
RET;


/* ====================== checks (kernel: non-preemptible, therefore atomic) ====================== */

/* Verify task context in memory. Input: R3 = context address (Thread.Stack.R). R3 is preserved. Clobbers R0-R7.
   Context resides INSIDE Thread struct, while task stack is below it: [base-STACK_SIZE, base), base = start of Thread. */
VerifyFrame:
MOV     R4                                    R3;
SUBI    R4          @SymbolAddress(Thread.Stack.R);
MOV     R5                                    R4;
SUBI    R5                            STACK_SIZE;
LDR     R2         R5                          0;
MOVI    R1                         STACK_CANARY;
JNEQL   R2         R1                 FailCanary21;
ADDI    R5                                    4;
LDR     R2         R3        @SymbolAddress(SP);
JGEQ    R2         R5                  VfSpLowOk;
MOV     R6                                    R5;
MOV     R5                                    R2;
MOVI    R7                       ERR_CTX_SP_LOW;
JMPI                                         Fault;
VfSpLowOk:
JGEQ    R4         R2                 VfSpHighOk;
MOV     R6                                    R4;
MOV     R5                                    R2;
MOVI    R7                      ERR_CTX_SP_HIGH;
JMPI                                         Fault;
VfSpHighOk:
LDR     R0         R3        @SymbolAddress(FP);
JGEQ    R0         R2                  VfFpLowOk;
MOV     R5                                    R0;
MOV     R6                                    R2;
MOVI    R7                            ERR_CTX_FP;
JMPI                                         Fault;
VfFpLowOk:
JGEQ    R4         R0                 VfFpHighOk;
MOV     R5                                    R0;
MOV     R6                                    R4;
MOVI    R7                            ERR_CTX_FP;
JMPI                                       Fault;
VfFpHighOk:
LDR     R0         R3        @SymbolAddress(PC);
JISBIT  R0                        0   FailCtxPc;
JISBIT  R0                        1   FailCtxPc;
ADDRL   R1                 @LabelAddress(ProgramEnd);
JGEQ    R1         R0                 VfPcOk;
FailCtxPc:
MOV     R5                                    R0;
MOVI    R6                                    0;
MOVI    R7                           ERR_CTX_PC;
JMPI                                         Fault;
VfPcOk:
RET;


/* Called from task (CHECK_STACK). Caller's SP and FP (its FP is in CALL frame: [FP+0]; frame: [FP+0]=old FP, [FP+4]=CALL addr, both big-endian)
   must reside within ITS task stack, and canary must be intact.
   Also records maximum stack used in thread.stackmax[Item]. Clobbers R0-R6. */
CheckStack:
LDRI    R0                          thread.Item;
MOV     R4                                    R0;
MULI    R0                                    4;
ADDRL   R1           @SymbolAddress(thread.tasks);
ADD     R0         R0                         R1;
LDR     R0         R0                          0;
SUBI    R0                         @size(Thread);
MOV     R1                                    SP;
ADDI    R1                                    8;
JGEQ    R0         R1                  CsHighOk;
MOV     R5                                    R1;
MOV     R6                                    R0;
MOVI    R7                        ERR_STACK_HIGH;
JMPI                                         Fault;
CsHighOk:
MOV     R2                                    R0;
SUBI    R2                            STACK_SIZE;
LDR     R3         R2                          0;
MOVI    R5                         STACK_CANARY;
JNEQL   R3         R5                 FailCanary35;
ADDI    R2                                    4;
JGEQ    R1         R2                  CsLowOk;
MOV     R5                                    R1;
MOV     R6                                    R2;
MOVI    R7                         ERR_STACK_LOW;
JMPI                                         Fault;
CsLowOk:
LDR     R3         FP                          0;
JGEQ    R3         R1                  CsFpLowOk;
MOV     R5                                    R3;
MOV     R6                                    R1;
MOVI    R7                               ERR_FP;
JMPI                                         Fault;
CsFpLowOk:
JGEQ    R0         R3                 CsFpHighOk;
MOV     R5                                    R3;
MOV     R6                                    R0;
MOVI    R7                               ERR_FP;
JMPI                                         Fault;
CsFpHighOk:
SUB     R3         R0                         R1;
ADDRL   R2         @SymbolAddress(thread.stackmax);
MULI    R4                                    4;
ADD     R2         R2                         R4;
LDR     R5         R2                          0;
JGEQ    R5         R3                  CsMaxOk;
SDR     R2         R3                          0;
CsMaxOk:
RET;


/* Self-test after task registration: stack layout, initial contexts, canaries, margin to data area. Clobbers R0-R7. */
SelfTest:
LDRI    R0                   thread.TaskCount;
MOVI    R1                               NTASKS;
JNEQL   R0         R1                   FailSelf;
MOVI    R2                                    0;
MOVI    R7                                    0;
ADDRL   R3           @SymbolAddress(thread.tasks);
SelfLoop:
LDR     R4         R3                          0;
SUBI    R4                         @size(Thread);
JFLSE   R7                              SelfFirst;
SUB     R0         R7                         R4;
MOVI    R1                         @size(Thread);
ADDI    R1                           STACK_SIZE;
JNEQL   R0         R1                   FailSelf;
SelfFirst:
MOV     R7                                    R4;
MOV     R5                                    R4;
ADDI    R5          @SymbolAddress(Thread.Stack.R);
LDR     R0         R5        @SymbolAddress(PC);
LDR     R1         R5      @SymbolAddress(CNXT);
JNEQL   R0         R1                   FailSelf;
LDR     R0         R5        @SymbolAddress(SP);
MOV     R1                                    R4;
JNEQL   R0         R1                   FailSelf;
LDR     R0         R5        @SymbolAddress(FP);
JNEQL   R0         R1                   FailSelf;
MOV     R6                                    R4;
SUBI    R6                            STACK_SIZE;
LDR     R0         R6                          0;
MOVI    R1                         STACK_CANARY;
JNEQL   R0         R1                   FailSelf;
ADDI    R3                                    4;
ADDI    R2                                    1;
MOVI    R0                               NTASKS;
JNEQL   R2         R0                    SelfLoop;
/* lowest task must not overlap program data (endmark is the last variable) */
ADDRL   R0            @SymbolAddress(endmark);
ADDI    R0                                    4;
JGEQ    R6         R0                    SelfOk;
MOV     R5                                    R6;
MOV     R6                                    R0;
MOVI    R7                             ERR_SELF;
JMPI                                         Fault;
SelfOk:
RET;


/* ---------- failure points: prepare R5 = Got, R6 = Exp, R7 = code and jump to Fault ---------- */
FailItem:
MOV     R5                                    R0;
MOV     R6                                    R1;
MOVI    R7                              ERR_ITEM;
JMPI                                         Fault;
FailFlow:
MOV     R5                                   R14;
MOV     R6                                    R0;
MOVI    R7                              ERR_FLOW;
JMPI                                         Fault;
FailRegs:
MOV     R5                                   R13;
MOV     R6                                    R0;
MOVI    R7                              ERR_REGS;
JMPI                                         Fault;
FailBal:
MOV     R5                                    R0;
MOV     R6                                    R1;
MOVI    R7                               ERR_BAL;
JMPI                                         Fault;
FailBase:
MOV     R5                                    R1;
MOV     R6                                    R0;
MOVI    R7                              ERR_BASE;
JMPI                                         Fault;
FailCanary21:
MOV     R5                                    R2;
MOV     R6                                    R1;
MOVI    R7                            ERR_CANARY;
JMPI                                         Fault;
FailCanary35:
MOV     R6                                    R5;
MOV     R5                                    R3;
MOVI    R7                            ERR_CANARY;
JMPI                                         Fault;
FailSelf:
MOV     R5                                    R0;
MOV     R6                                    R1;
MOVI    R7                              ERR_SELF;
JMPI                                         Fault;
/* legacy argument checks at the start of FuncX1.. jump here: R1 = (actual - expected) */
Exitprog:
MOV     R5                                    R1;
MOVI    R6                                    0;
MOVI    R7                               ERR_ARG;
JMPI                                         Fault;


/* Latch first error in diag, send UART message, and halt VM in MODEERROR:
   PLC outputs are turned off, watchdog timer is fed, and IDE can read diag.
   Input: R7 = code, R5 = Got, R6 = Exp. */
Fault:
LDRI    R0                            diag.Code;
JTRUE   R0                            FaultHalt;
SDRI    R7                            diag.Code;
SDRI    R5                             diag.Got;
SDRI    R6                             diag.Exp;
LDRI    R0                          thread.Item;
SDRI    R0                            diag.Task;
MOV     R0                                    SP;
SDRI    R0                              diag.AtSP;
MOV     R0                                    FP;
SDRI    R0                              diag.AtFP;
ADDRL   R0       @SymbolAddress(tproj.MSG_FAULT);
EXTFN   R0         R0          R0              32;
FaultHalt:
MODE                                            4;
JMPI                                    FaultHalt;


IO_Scan_:
ADDRL   R6    @SymbolAddress(thread.compltimes);
LDR     R5         R6                         0;
ADDI    R5                                    1;
SDR     R6         R5                         0;

LDRI     R0                      system.Time; 
LDRI     R1                  system.AddrTime; 
LDPHY    R1          R1                    ;
SUB      R0          R1                   R0; 

MOVI     R2                             1000;
JGEQ     R2          R0                    4; 
SDRI     R1                      system.Time;
ADDRL    R0    @SymbolAddress( tproj.MSG_IO);
EXTFN    R0          R0      R0           32; 

/* Every 5 s - print preemption and stack diagnostic summary */
LDRI     R0                      diag.LastPrint;
LDRI     R1                  system.AddrTime; 
LDPHY    R1          R1                    ;
SUB      R0          R1                   R0; 
MOVI     R2                             5000;
JGEQ     R2          R0                    4; 
SDRI     R1                      diag.LastPrint;
ADDRL    R0    @SymbolAddress( tproj.MSG_DIAG);
EXTFN    R0          R0      R0           32; 

/* Inputs: GPIOA->IDR (INA_phy): PA5, PA6, PA7 */
LDRI   R3         system.INA_phy;
LDPHY  R3                     R3;
READ_PIN(DI_0, 5)
READ_PIN(DI_1, 6)
READ_PIN(DI_2, 7)

/* Analog inputs PA0, PA1, PB7 (EXTFN 33..35, 0..4095) */
EXTFN R0 R0 R0 33;
SDRI  R0 system.emodule_.AI0;
SDRI  R0 aiv0;
EXTFN R0 R0 R0 34;
SDRI  R0 system.emodule_.AI1;
SDRI  R0 aiv1;
EXTFN R0 R0 R0 35;
SDRI  R0 system.emodule_.AI2;
SDRI  R0 aiv2;

/* Outputs: read-modify-write, leave unrelated bits untouched (PA4 - hardware LED, PA7 - input, etc.) */
MOVI  R15                      0;
WRITE_PIN(DO_0, 8)
WRITE_PIN(DO_1, 11)
WRITE_PIN(DO_2, 12)
LDRI  R14         system.IOA_phy;
LDPHY R13                    R14;
MOV   R4                     R13;
ANDI  R4      0             6400;
SUB   R13   R13               R4;
OR    R13   R13              R15;
SDPHY R14                    R13;

MOVI  R15                      0;
WRITE_PIN(DO_3, 6)
LDRI  R14         system.IOB_phy;
LDPHY R13                    R14;
MOV   R4                     R13;
ANDI  R4      0               64;
SUB   R13   R13               R4;
OR    R13   R13              R15;
SDPHY R14                    R13;

JMPI                 Taskmanager;


redrobmarg:
NOP 0;

TaskA:
INC_COMPLTIME(4)
PATTERN_SET(1)
CHECK_BASE
MOVI  R0                 0;
MOVI  R1                 3;
ADD   R2    R1          R0;
ADDI  R1               167;
PUSH                    R2;
PUSH                    R1;
CALL                FuncA1;
POP                     R0;
POP                     R0;
SUBI  R0                 3;
JTRUE R0 Exitprog;
FLOW(18)
PATTERN_CHECK(1)
JMPI TaskA;
MODE                    10;

TaskB:
INC_COMPLTIME(8)
PATTERN_SET(2)
CHECK_BASE
MOVI  R0                 0;
MOVI  R1                 4;
ADD   R2    R1          R0;
ADDI  R1               146;
PUSH                    R2;
PUSH                    R1;
CALL                FuncB1;
POP                     R0;
POP                     R0;
SUBI  R0                 4;
JTRUE R0 Exitprog;
FLOW(17)
PATTERN_CHECK(2)
JMPI TaskB;
MODE                    10;

TaskC:
INC_COMPLTIME(12)
PATTERN_SET(3)
CHECK_BASE
MOVI  R0                 0;
MOVI  R1                 5;
ADD   R2    R1          R0;
ADDI  R1               125;
PUSH                    R2;
PUSH                    R1;
CALL                FuncC1;
POP                     R0;
POP                     R0;
SUBI  R0                 5;
JTRUE R0 Exitprog;
FLOW(19)
PATTERN_CHECK(3)
JMPI TaskC;
MODE                    10;

TaskD:
INC_COMPLTIME(16)
PATTERN_SET(4)
CHECK_BASE
FLOW(0)
PATTERN_CHECK(4)
FLOW(1)
CALL FuncD1;
FLOW(29)
FLOW(30)
PATTERN_CHECK(4)
FLOW(31)
FLOW(32)
PATTERN_CHECK(4)
JMPI TaskD;
MODE                    10;

TaskE:
INC_COMPLTIME(20)
PATTERN_SET(5)
CHECK_BASE
FLOW(0)
PATTERN_CHECK(5)
FLOW(1)
CALL FuncE1;
FLOW(30)
PATTERN_CHECK(5)
FLOW(31)
FLOW(32)
FLOW(33)
PATTERN_CHECK(5)
JMPI TaskE;
MODE                    10;

TaskF:
INC_COMPLTIME(24)
PATTERN_SET(6)
CHECK_BASE
MOVI  R0                 0;
MOVI  R1                 9;
ADD   R2    R1          R0;
ADDI  R1               191;
PUSH                    R2;
PUSH                    R1;
CALL                FuncF1;
POP                     R0;
POP                     R0;
SUBI  R0                 9;
JTRUE R0 Exitprog;
FLOW(13)
PATTERN_CHECK(6)
JMPI TaskF;
MODE                    10;

FuncA1:
MOV   R0               FP;
LDR   R1      R0        8;
SUBI  R1              170;
JTRUE R1         Exitprog;
CHECK_STACK
FLOW(0)
CALL FuncA2;
FLOW(15)
PATTERN_CHECK(1)
CHECK_TASK_ITEM(1)
FLOW(16)
CHECK_FRAME(0)
FLOW(17)
RET;
MODE 10;

FuncA2:
CHECK_STACK
FLOW(1)
FLOW(2)
CHECK_TASK_ITEM(1)
PATTERN_CHECK(1)
CALL FuncA3;
FLOW(11)
FLOW(12)
CHECK_TASK_ITEM(1)
PATTERN_CHECK(1)
FLOW(13)
CHECK_FRAME(0)
FLOW(14)
RET;
MODE 10;

FuncA3:
CHECK_STACK
FLOW(3)
MOVI  R0                 0;
MOVI  R1                 1;
ADD   R2    R1          R0;
ADDI  R1               119;
PUSH                    R2;
PUSH                    R1;
CALL FuncA4;
PATTERN_CHECK(1)
FLOW(8)
FLOW(9)
CHECK_TASK_ITEM(1)
PATTERN_CHECK(1)
CHECK_FRAME(8)
FLOW(10)
RET;
MODE 10;

FuncA4:
MOV   R0               FP;
LDR   R1      R0        8;
SUBI  R1              120;
JTRUE R1         Exitprog;
CHECK_STACK
FLOW(4)
TOGGLE_EVERY(0, 500, DO_0)
FLOW(5)
CHECK_TASK_ITEM(1)
FLOW(6)
CHECK_FRAME(0)
FLOW(7)
RET;
MODE 10;

FuncB1:
MOV   R0               FP;
LDR   R1      R0        8;
SUBI  R1              150;
JTRUE R1         Exitprog;
CHECK_STACK
FLOW(0)
CALL FuncB2;
FLOW(14)
FLOW(15)
CHECK_TASK_ITEM(2)
PATTERN_CHECK(2)
CHECK_FRAME(0)
FLOW(16)
RET;
MODE 10;

FuncB2:
CHECK_STACK
FLOW(1)
FLOW(2)
PATTERN_CHECK(2)
CHECK_TASK_ITEM(2)
FLOW(3)
CALL FuncB3;
FLOW(11)
FLOW(12)
CHECK_TASK_ITEM(2)
PATTERN_CHECK(2)
CHECK_FRAME(0)
FLOW(13)
RET;
MODE 10;

FuncB3:
CHECK_STACK
FLOW(4)
MOVI  R0                 0;
MOVI  R1                 8;
ADD   R2    R1          R0;
ADDI  R1               172;
PUSH                    R2;
PUSH                    R1;
CALL FuncB4;
FLOW(8)
FLOW(9)
CHECK_TASK_ITEM(2)
PATTERN_CHECK(2)
CHECK_FRAME(8)
FLOW(10)
RET;
MODE 10;

FuncB4:
MOV   R0               FP;
LDR   R1      R0        8;
SUBI  R1              180;
JTRUE R1         Exitprog;
CHECK_STACK
FLOW(5)
TOGGLE_EVERY(4, 750, DO_1)
FLOW(6)
CHECK_TASK_ITEM(2)
PATTERN_CHECK(2)
CHECK_FRAME(0)
FLOW(7)
RET;
MODE 10;

FuncC1:
MOV   R0               FP;
LDR   R1      R0        8;
SUBI  R1              130;
JTRUE R1         Exitprog;
CHECK_STACK
FLOW(0)
CALL FuncC2;
FLOW(17)
CHECK_TASK_ITEM(3)
PATTERN_CHECK(3)
CHECK_FRAME(0)
FLOW(18)
RET;
MODE 10;

FuncC2:
CHECK_STACK
FLOW(1)
FLOW(2)
CHECK_TASK_ITEM(3)
PATTERN_CHECK(3)
CALL FuncC3;
FLOW(14)
PATTERN_CHECK(3)
CHECK_TASK_ITEM(3)
FLOW(15)
CHECK_FRAME(0)
FLOW(16)
RET;
MODE 10;

FuncC3:
CHECK_STACK
FLOW(3)
FLOW(4)
CHECK_TASK_ITEM(3)
FLOW(5)
CALL FuncC4;
PATTERN_CHECK(3)
CHECK_TASK_ITEM(3)
FLOW(12)
CHECK_FRAME(0)
FLOW(13)
RET;
MODE 10;

FuncC4:
CHECK_STACK
FLOW(6)
MOVI  R0                 0;
MOVI  R1                 7;
ADD   R2    R1          R0;
ADDI  R1               133;
PUSH                    R2;
PUSH                    R1;
CALL FuncC5;
FLOW(9)
FLOW(10)
CHECK_TASK_ITEM(3)
CHECK_FRAME(8)
FLOW(11)
RET;
MODE 10;

FuncC5:
MOV   R0               FP;
LDR   R1      R0        8;
SUBI  R1              140;
JTRUE R1         Exitprog;
CHECK_STACK
FLOW(7)
TOGGLE_EVERY(8, 1250, DO_2)
CHECK_TASK_ITEM(3)
PATTERN_CHECK(3)
CHECK_FRAME(0)
FLOW(8)
RET;
MODE 10;

FuncD1:
CHECK_STACK
FLOW(2)
FLOW(3)
PATTERN_CHECK(4)
FLOW(4)
CHECK_TASK_ITEM(4)
FLOW(5)
PATTERN_CHECK(4)
CALL FuncD2;
FLOW(26)
FLOW(27)
CHECK_TASK_ITEM(4)
PATTERN_CHECK(4)
CHECK_FRAME(0)
FLOW(28)
RET;
MODE 10;

FuncD2:
CHECK_STACK
FLOW(6)
FLOW(7)
FLOW(8)
CHECK_TASK_ITEM(4)
PATTERN_CHECK(4)
CALL FuncD3;
PATTERN_CHECK(4)
FLOW(23)
CHECK_TASK_ITEM(4)
FLOW(24)
PATTERN_CHECK(4)
CHECK_FRAME(0)
FLOW(25)
RET;
MODE 10;

FuncD3:
CHECK_STACK
FLOW(9)
FLOW(10)
FLOW(11)
CHECK_TASK_ITEM(4)
PATTERN_CHECK(4)
CALL FuncD4;
FLOW(19)
PATTERN_CHECK(4)
CHECK_TASK_ITEM(4)
FLOW(20)
FLOW(21)
CHECK_FRAME(0)
FLOW(22)
RET;
MODE 10;

FuncD4:
CHECK_STACK
FLOW(12)
MOVI  R0                 0;
MOVI  R1                 3;
ADD   R2    R1          R0;
ADDI  R1                87;
PUSH                    R2;
PUSH                    R1;
CALL FuncD5;
PATTERN_CHECK(4)
CHECK_TASK_ITEM(4)
FLOW(17)
CHECK_FRAME(8)
FLOW(18)
RET;
MODE 10;

FuncD5:
MOV   R0               FP;
LDR   R1      R0        8;
SUBI  R1               90;
JTRUE R1         Exitprog;
CHECK_STACK
FLOW(13)
TOGGLE_EVERY(12, 1000, DO_3)
FLOW(14)
CHECK_TASK_ITEM(4)
FLOW(15)
CHECK_FRAME(0)
FLOW(16)
RET;
MODE 10;

FuncE1:
CHECK_STACK
FLOW(2)
FLOW(3)
PATTERN_CHECK(5)
CHECK_TASK_ITEM(5)
FLOW(4)
FLOW(5)
CALL FuncE2;
PATTERN_CHECK(5)
FLOW(26)
FLOW(27)
CHECK_TASK_ITEM(5)
PATTERN_CHECK(5)
FLOW(28)
CHECK_FRAME(0)
FLOW(29)
RET;
MODE 10;

FuncE2:
CHECK_STACK
FLOW(6)
PATTERN_CHECK(5)
CHECK_TASK_ITEM(5)
FLOW(7)
FLOW(8)
CALL FuncE3;
FLOW(22)
PATTERN_CHECK(5)
CHECK_TASK_ITEM(5)
FLOW(23)
FLOW(24)
CHECK_FRAME(0)
FLOW(25)
RET;
MODE 10;

FuncE3:
CHECK_STACK
FLOW(9)
PATTERN_CHECK(5)
FLOW(10)
CHECK_TASK_ITEM(5)
FLOW(11)
CALL FuncE4;
PATTERN_CHECK(5)
FLOW(20)
CHECK_TASK_ITEM(5)
CHECK_FRAME(0)
FLOW(21)
RET;
MODE 10;

FuncE4:
CHECK_STACK
FLOW(12)
PATTERN_CHECK(5)
CHECK_TASK_ITEM(5)
CALL FuncE5;
FLOW(17)
FLOW(18)
CHECK_TASK_ITEM(5)
CHECK_FRAME(0)
FLOW(19)
RET;
MODE 10;

FuncE5:
CHECK_STACK
FLOW(13)
FLOW(14)
FLOW(15)
PATTERN_CHECK(5)
TOGGLE_EVERY(16, 2000, DO_4)
CHECK_TASK_ITEM(5)
CHECK_FRAME(0)
FLOW(16)
RET;
MODE 10;

FuncF1:
MOV   R0               FP;
LDR   R1      R0        8;
SUBI  R1              200;
JTRUE R1         Exitprog;
CHECK_STACK
FLOW(0)
MOVI  R2               16;
PUSH                   R2;
DIVI  R2                2;
PUSH                   R2;
MOVI  R3               24;
PUSH                   R3;
CALL               FuncF2;
POP                    R3;
SUBI  R3               24;
JTRUE R3         Exitprog;
POP                    R3;
SUBI R3                 8;
JTRUE R3         Exitprog;
POP                    R4;
SUBI R4                16;
JTRUE R4         Exitprog;
CHECK_TASK_ITEM(6)
CHECK_FRAME(0)
FLOW(12)
RET;
MODE 10;

FuncF2:
MOV   R0               FP;
LDR   R1      R0        8;
SUBI  R1               24;
JTRUE R1         Exitprog;
CHECK_STACK
FLOW(1)
MOVI  R2               32;
PUSH                   R2;
DIVI  R2                2;
PUSH                   R2;
MOVI  R3               26;
PUSH                   R3;
CALL               FuncF3;
POP                    R3;
SUBI  R3               26;
JTRUE R3         Exitprog;
POP                    R3;
SUBI R3                16;
JTRUE R3         Exitprog;
POP                    R4;
SUBI R4                32;
JTRUE R4         Exitprog;
CHECK_TASK_ITEM(6)
CHECK_FRAME(0)
FLOW(11)
RET;
MODE 10;

FuncF3:
MOV   R0               FP;
LDR   R1      R0        8;
SUBI  R1               26;
JTRUE R1         Exitprog;
CHECK_STACK
FLOW(2)
MOVI  R2               48;
PUSH                   R2;
DIVI  R2                2;
PUSH                   R2;
MOVI  R3               12;
PUSH                   R3;
CALL               FuncF4;
POP                    R3;
SUBI  R3               12;
JTRUE R3         Exitprog;
POP                    R3;
SUBI R3                24;
JTRUE R3         Exitprog;
POP                    R4;
SUBI R4                48;
JTRUE R4         Exitprog;
CHECK_TASK_ITEM(6)
CHECK_FRAME(0)
FLOW(10)
RET;
MODE 10;

FuncF4:
MOV   R0               FP;
LDR   R1      R0        8;
SUBI  R1               12;
JTRUE R1         Exitprog;
CHECK_STACK
FLOW(3)
MOVI  R2               50;
PUSH                   R2;
DIVI  R2                2;
PUSH                   R2;
MOVI  R3               20;
PUSH                   R3;
CALL               FuncF5;
POP                    R3;
SUBI  R3               20;
JTRUE R3         Exitprog;
POP                    R3;
SUBI R3                25;
JTRUE R3         Exitprog;
POP                    R4;
SUBI R4                50;
JTRUE R4         Exitprog;
CHECK_TASK_ITEM(6)
CHECK_FRAME(0)
FLOW(9)
RET;
MODE 10;

FuncF5:
CHECK_STACK
FLOW(4)
FLOW(5)
PATTERN_CHECK(6)
FLOW(6)
TOGGLE_EVERY(20, 3000, DO_5)
FLOW(7)
CHECK_TASK_ITEM(6)
PATTERN_CHECK(6)
CHECK_FRAME(0)
FLOW(8)
RET;
MODE 10;

ProgramEnd:
MODE 4;
JMPI ProgramEnd;
.EndProgram
