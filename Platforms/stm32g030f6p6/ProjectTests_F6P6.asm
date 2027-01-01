/*
java -jar asm-compiler.jar ProjectTests_F6P6.asm <out_dir> ProjectTests_F6P6.wia
Тест вытесняющей многозадачности для STM32G030F6P6 (TSSOP20, 32 КБ flash, 8 КБ ОЗУ).
Карта ввода-вывода - как в STM32G030F6P6_1.xml:
  DI_0..DI_2 = PA5 PA6 PA7 (GPIOA->IDR), DO_0..DO_3 = PA8 PA11 PA12 PB6, AI0..AI2 = PA0 PA1 PB7 (EXTFN 33..35).
  PA4 (светодиод железа) и PA14 (кнопка железа) принадлежат прошивке и в ПЛК-логике не участвуют.
  DO_4, DO_5 - виртуальные выходы (нет ножек): их переключают задачи E и F, видно только в сообщении UART.
Вытеснение: ни одна задача не отдаёт управление сама (нет MODE 3, нет ожидания периода) - все 6 задач
крутятся в бесконечных циклах, а переключает их только таймер (квант в R31).
Ядро (всё до метки redrobmarg: планировщик, IO_Scan_, проверки) не вытесняется.
Размер образа не должен превышать 8160 байт (область образа на F6P6 - 4 страницы по 2 КБ минус заголовок 32 Б).
java -jar "C:\_3osheet\wia32v0.9.jar" "C:\VSCode\ProgramVM\F6P6\ProjectTests_F6P6.asm" "C:\VSCode\ProgramVM\F6P6\" "ProjectTests_F6P6.bin"

*/
.Preprocessor
    #define CONTEXT_SWITCH_MSEC 2
    #define READ_PIN(pin_name, shift_val)  MOV R4 R3; SHRI R4 0 shift_val; ANDI R4 0 1; SDBI R4 system.emodule_.pin_name
    #define WRITE_PIN(pin_name, shift_val) LDBI R14 system.emodule_.pin_name; ANDI R14 0 1; SHLI R14 0 shift_val; OR R15 R14 R15
    /* Инвертировать выход не чаще раза в ms миллисекунд (метка времени в thread.lastToggle[off/4]). Портит R1-R6.
       Задача при этом не ждёт: между переключениями она занята работой и вытесняется по таймеру. */
    #define TOGGLE_EVERY(off, ms, pin_name) LDRI R1 system.AddrTime; LDPHY R1 R1; ADDRL R2 @SymbolAddress(thread.lastToggle); LDR R3 R2 off; SUB R4 R1 R3; MOVI R5 ms; JGEQ R5 R4 5; SDR R2 R1 off; LDBI R6 system.emodule_.pin_name; RBIT R6 0; SDBI R6 system.emodule_.pin_name
    #define REGISTER_TASK(isactive,period, label)  MOVI R0 isactive; MOVI R13 period; ADDRL CNXT @LabelAddress(label); CALL AddTask
    #define INC_COMPLTIME(offset)         ADDRL R6 @SymbolAddress(thread.compltimes); LDR R5 R6 offset; ADDI R5 1; SDR R6 R5 offset

    /* ---------- параметры стеков и вытеснения ---------- */
    #define STACK_SIZE        160       /* байт стека на задачу (было 128). Измерено: F/G занимают до 96 (+8 кадр проверки); при 8 задачах больше нельзя - не хватит ОЗУ */
    #define STACK_CANARY      99        /* значение-канарейка в самом нижнем слове стека задачи */
    #define NTASKS            7         /* задач всего: IO_Scan_ + TaskA..TaskF */
    #define SLICE_LIMIT_MS    50        /* квант дольше этого времени = вытеснение не работает */

    /* ---------- коды ошибок (diag.Code) ---------- */
    #define ERR_ITEM          1         /* thread.Item не равен номеру выполняющейся задачи             Got=Item        Exp=ожидаемый */
    #define ERR_FLOW          2         /* нарушен порядок шагов (вызовов/возвратов)                    Got=R14         Exp=шаг       */
    #define ERR_REGS          3         /* регистр-образец R13 испорчен (потеря регистров при вытеснении) Got=R13       Exp=образец   */
    #define ERR_BAL           4         /* SP при выходе из функции не соответствует числу PUSH/POP     Got=SP          Exp=ожидаемый */
    #define ERR_BASE          5         /* в начале итерации SP/FP не равны вершине стека задачи         Got=SP|FP       Exp=base      */
    #define ERR_STACK_HIGH    6         /* SP выше вершины стека задачи                                  Got=SP          Exp=base      */
    #define ERR_STACK_LOW     7         /* переполнение: SP вошёл в канарейку или ниже                   Got=SP          Exp=lo+4      */
    #define ERR_FP            8         /* FP вне [SP, base]                                             Got=FP          Exp=границы   */
    #define ERR_CANARY        9         /* канарейка стека перезаписана                                  Got=значение    Exp=99        */
    #define ERR_CTX_SP_LOW   10         /* в сохранённом контексте SP ниже допустимого                   Got=SP          Exp=lo+4      */
    #define ERR_CTX_SP_HIGH  11         /* в сохранённом контексте SP выше base                          Got=SP          Exp=base      */
    #define ERR_CTX_FP       12         /* в сохранённом контексте FP вне [SP, base]                     Got=FP          Exp=границы   */
    #define ERR_CTX_PC       13         /* в сохранённом контексте PC не код / не выровнен               Got=PC                        */
    #define ERR_PREEMPT      14         /* вытеснение произошло внутри ядра (PC <= redrobmarg)           Got=PC          Exp=redrobmarg*/
    #define ERR_SLICE        15         /* (не используется: превышение кванта только считается в diag.SliceOver) */
    #define ERR_ARG          16         /* испорчен аргумент в стеке (проверки в начале FuncX1..)        Got=разность                  */
    #define ERR_SELF         17         /* самотест после AddTask: раскладка стеков/контекстов неверна   Got/Exp зависят от шага       */

    /* ---------- проверки ---------- */
    /* Выполняющаяся задача = thread.Item (портит R0,R1) */
    #define CHECK_TASK_ITEM(id)    LDRI R0 thread.Item; MOVI R1 id; JNEQL R0 R1 FailItem
    /* Стек вызывающего в границах своей задачи + канарейка + запоминание максимума (портит R0-R6).
       FP вызывающего CheckStack читает сам из кадра CALL: [FP+0] (кадр хранит байты старшим вперёд, как PUSH/POP - читается обычным LDR) */
    #define CHECK_STACK            CALL CheckStack;
    /* В начале итерации SP == FP == вершина стека задачи = tasks[Item] - sizeof(Thread) (портит R0,R1) */
    #define CHECK_BASE             LDRI R0 thread.Item; MULI R0 4; ADDRL R1 @SymbolAddress(thread.tasks); ADD R0 R0 R1; LDR R0 R0 0; SUBI R0 @size(Thread); MOV R1 SP; JNEQL R1 R0 FailBase; MOV R1 FP; JNEQL R1 R0 FailBase
    /* Образец в R13 + счётчик шагов в R14. Проверяют, что вытеснение не теряет регистры (портит R0) */
    #define PATTERN_SET(id)        MOVI R13 id; MULI R13 4660; ADDI R13 21845; MOVI R14 0
    #define PATTERN_CHECK(id)      MOVI R0 id; MULI R0 4660; ADDI R0 21845; JNEQL R13 R0 FailRegs
    /* n-й шаг потока: R14 обязан быть n, затем R14 = n+1 (портит R0) */
    #define FLOW(n)                MOVI R0 n; JNEQL R14 R0 FailFlow; ADDI R14 1
    /* Баланс стека перед RET: SP == FP - n, где n = 4*(PUSH-POP) в функции (портит R0,R1) */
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
    lastToggle:            dword[8];      /* время (мс) последнего переключения выхода DO_n (n = индекс) */
    stackmax:              dword[8];      /* максимум занятого стека задачи, байт (измеряет CheckStack) */
}

Diag typedef{
    Code:           dword;      /* код первой ошибки (0 - ошибок нет), см. ERR_* */
    Task:           dword;      /* номер задачи (thread.Item) в момент ошибки */
    Got:            dword;      /* что получили */
    Exp:            dword;      /* что ожидали */
    AtSP:           dword;      /* SP в момент ошибки */
    AtFP:           dword;      /* FP в момент ошибки */
    Preempt:        dword;      /* число вытеснений (SaveContext) */
    Switch:         dword;      /* число запусков задач планировщиком */
    SliceStart:     dword;      /* время (мс) последнего запуска задачи */
    SliceMax:       dword;      /* максимальный квант, мс */
    SliceOver:      dword;      /* сколько раз квант превысил SLICE_LIMIT_MS (не ошибка: см. комментарий в SaveContext) */
    LastPrint:      dword;      /* время последнего вывода MSG_DIAG */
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
    MSG_IO:         byte[520];      /* под текст MSG_IO; было 680: образ обязан влезть в 8160 байт (F6P6) */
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

 /* Физические адреса регистров портов STM32G030F6P6 (как в STM32G030F6P6_1.xml) */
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
aiv0:          dword;      /* копии AI0..AI2 для печати: %d(адрес<=124) печатает РЕГИСТР, а system.emodule_.AI0 лежит по адресу 58 */
aiv1:          dword;
aiv2:          dword;
endmark:       dword;      /* объявлена последней: за ней кончается область данных, ниже её стеки задач лезть не должны */

system.Interrupt  =100;
system.emodule_.Ptr8t=1;

.EndDeclaration
.EndDataSection


.Program
/* Стартовый адрес, читаем флаги */
RWCNTX RDCD                             R0;

/* В зависимости от флага - сохраняем контекст , вызываем планировщик или если флагов нет - инициализируем систему. */
JISBIT R0 0                    Taskmanager;
JISBIT R0 1                    SaveContext;
CALL InitialManager;
JMPI Taskmanager;
NOP 0;

/* Вытеснение (или MODE 3): контекст задачи сохраняется в память, затем проверяется и планировщик ищет следующую задачу. */
SaveContext:
/* Сохранять контекст можно только если уже запущена какая-то задача: иначе CurrentContext == 0 и контекст
   (64 байта) был бы записан по адресу 0, поверх данных программы. */
LDRI    R0                  thread.CurrentContext;
JTRUE   R0                            SaveCtxSet;
MOVI    R5                                    0;
MOVI    R6                                    0;
MOVI    R7                           ERR_PREEMPT;
JMPI                                         Fault;
SaveCtxSet:
RWCNTX     WRITE                thread.CurrentContext;
RWCNTX     WRCD                                    2;

/* статистика вытеснений */
LDRI    R0                        diag.Preempt;
ADDI    R0                                   1;
SDRI    R0                        diag.Preempt;

/* сохранённый контекст: канарейка стека, SP, FP, PC */
LDRI    R3                  thread.CurrentContext;
CALL    VerifyFrame;

/* Вытеснять можно только код задач: сохранённый PC обязан быть выше redrobmarg
   (IO_Scan_ в ядре не вытесняется и до сюда не доходит). */
LDR     R0         R3   @SymbolAddress(PC);
ADDRL   R1               @LabelAddress(redrobmarg);
JGRE    R0         R1                  SavePcOk;
MOV     R5                                    R0;
MOV     R6                                    R1;
MOVI    R7                           ERR_PREEMPT;
JMPI                                         Fault;
SavePcOk:

/* длительность кванта: от запуска задачи до сохранения */
LDRI    R1                   system.AddrTime;
LDPHY   R1         R1;
LDRI    R0                    diag.SliceStart;
SUB     R2         R1                      R0;
LDRI    R0                      diag.SliceMax;
JGEQ    R0         R2                  SliceMaxOk;
SDRI    R2                      diag.SliceMax;
SliceMaxOk:
/* Квант мерится по настенным часам, а пока ВМ обслуживает UART (cpu.State = MODEUARTRX: приём кадра IDE и
   блокирующая отправка ответа на 19200 бод) вытеснение по таймеру заблокировано. Поэтому на плате при
   подключённой IDE квант может законно растянуться на сотни мс - это НЕ отказ вытеснения, и ВМ тут
   не останавливаем: только считаем (diag.SliceOver) и помним максимум (diag.SliceMax). */
MOVI    R0                      SLICE_LIMIT_MS;
JGEQ    R0         R2                  SliceOk;
LDRI    R0                      diag.SliceOver;
ADDI    R0                                   1;
SDRI    R0                      diag.SliceOver;
SliceOk:
JMPI                                      Taskmanager;
NOP 0;


InitialManager:
/* R28 - при запуске виртуальной машины хранит адрес физической переменной таймера. */
MOV   R0                                 R28;
SDRI  R0                     system.AddrTime;
/* R31 - The time quantum for a task, after which SysTick resets the counter to 0 while saving the registers to the shadow core. */
MOVI  R31               CONTEXT_SWITCH_MSEC;

/* Метка redrobmarg служит границей ядра или критического кода. */
ADDRL R0           @LabelAddress(redrobmarg);
MOV   R29                                 R0;

/* Далее R28 содержит уровень стека который уменьшается с каждой добавленной задачей.
   Первые 64 байта ниже SP заняты кадрами CALL самой инициализации - структуры задач их затирать не должны. */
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
/* самотест раскладки стеков и начальных контекстов, потом сообщение в UART */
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

/* запуск задачи: счётчик, время старта кванта, проверка контекста перед загрузкой в регистры */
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


/* ====================== проверки (ядро: не вытесняются, поэтому атомарны) ====================== */

/* Проверка контекста задачи в памяти.  Вход: R3 = адрес контекста (Thread.Stack.R). R3 не портится. Портит R0-R7.
   Контекст лежит ВНУТРИ структуры Thread, а стек задачи - ниже её:  [base-STACK_SIZE, base),  base = начало Thread. */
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


/* Вызывается из задачи (CHECK_STACK). SP и FP ВЫЗЫВАЮЩЕГО (его FP лежит в кадре CALL: [FP+0]; кадр: [FP+0]=старый FP, [FP+4]=адрес CALL, оба старшим байтом вперёд)
   должны лежать в стеке ЕГО задачи, канарейка цела.
   Заодно запоминает максимум занятого стека в thread.stackmax[Item]. Портит R0-R6. */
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


/* Самотест после регистрации задач: раскладка стеков, начальные контексты, канарейки, запас до данных. Портит R0-R7. */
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
/* нижняя задача не должна залезать в данные программы (endmark - последняя переменная) */
ADDRL   R0            @SymbolAddress(endmark);
ADDI    R0                                    4;
JGEQ    R6         R0                    SelfOk;
MOV     R5                                    R6;
MOV     R6                                    R0;
MOVI    R7                             ERR_SELF;
JMPI                                         Fault;
SelfOk:
RET;


/* ---------- точки отказа: подготавливают R5 = Got, R6 = Exp, R7 = код и идут в Fault ---------- */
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
/* сюда ведут старые проверки аргументов в начале FuncX1..: R1 = (значение - ожидаемое) */
Exitprog:
MOV     R5                                    R1;
MOVI    R6                                    0;
MOVI    R7                               ERR_ARG;
JMPI                                         Fault;


/* Фиксация первой ошибки в diag, сообщение в UART и остановка ВМ в MODEERROR:
   выходы ПЛК выключаются, сторожевой таймер кормится, а IDE может читать diag.
   Вход: R7 = код, R5 = Got, R6 = Exp. */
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

/* Раз в 5 с - сводка диагностики вытеснения и стеков */
LDRI     R0                      diag.LastPrint;
LDRI     R1                  system.AddrTime; 
LDPHY    R1          R1                    ;
SUB      R0          R1                   R0; 
MOVI     R2                             5000;
JGEQ     R2          R0                    4; 
SDRI     R1                      diag.LastPrint;
ADDRL    R0    @SymbolAddress( tproj.MSG_DIAG);
EXTFN    R0          R0      R0           32; 

/* Входы: GPIOA->IDR (INA_phy): PA5, PA6, PA7 */
LDRI   R3         system.INA_phy;
LDPHY  R3                     R3;
READ_PIN(DI_0, 5)
READ_PIN(DI_1, 6)
READ_PIN(DI_2, 7)

/* Аналоговые входы PA0, PA1, PB7 (EXTFN 33..35, 0..4095) */
EXTFN R0 R0 R0 33;
SDRI  R0 system.emodule_.AI0;
SDRI  R0 aiv0;
EXTFN R0 R0 R0 34;
SDRI  R0 system.emodule_.AI1;
SDRI  R0 aiv1;
EXTFN R0 R0 R0 35;
SDRI  R0 system.emodule_.AI2;
SDRI  R0 aiv2;

/* Выходы: чтение-изменение-запись, чужие биты (PA4 - светодиод железа, PA7 - вход и др.) не трогаем */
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