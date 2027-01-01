<img width="1599" height="850" alt="IDErng" src="https://github.com/user-attachments/assets/a3aa175a-0e67-4aba-a0da-a4a20048587d" />
# WIA32 Embedded PLC SDK

All-in-one Software Development Kit for the **WIA32 Embedded PLC Platform** targeting ultra-low-resource microcontrollers (such as **STM32G030F6P6** with 32 KB Flash and 8 KB RAM).

This repository bundles the desktop IDE, bytecode compiler, microcontroller runtime firmware, HMI/graphics libraries, and ready-to-run Ladder Logic (LD) example projects in a single package.

---

## 📦 What's Included

* **`3osheet.jar` (3o|||sheet IDE)** — Lightweight cross-platform Java IDE for Ladder Logic (LD) programming, HMI screen design, and online variable monitoring/debugging.
* **`asm-compiler.jar` (WIA32 Compiler)** — Compiles Ladder Logic, functions, and HMI definitions into compact bytecode for the WIA32 virtual machine.
* **`stm32g030f6p6/` (Target Firmware)** — Prebuilt runtime and scheduler firmware for `STM32G030F6P6`.
* **`wia32_ladder_example/` (Examples & Libraries)** — Ready-to-open `.xml` projects and the `Libs.xml` graphical/IEC widget library (`Tank`, `Boiler`, `Valve`, `Fan`, `Thermo`, `Gauge`, `Pipes`, `Lamps`).

---

## 📂 Repository Structure

```text
WIA32-Embedded-PLC-SDK/
├── stm32g030f6p6/              # Prebuilt STM32G030F6P6 runtime firmware
├── wia32_ladder_example/       # Sample Ladder Logic & HMI projects + widget library
│   ├── Blink_TON.xml                 # Pulse generator, TON timers, CTU counter, Modbus Master
│   ├── WIA32F6P6.xml                 # Preemptive RTOS multitasking & nested function calls
│   ├── WIA32F6P6_ModbusRtc_lite.xml  # Hardware RTC, weekly scheduler (SCH), Modbus & HMI widgets
│   └── Libs.xml                      # Reusable graphical & IEC function block library
├── 3osheet.jar                 # 3o|||sheet desktop IDE
├── asm-compiler.jar            # WIA32 bytecode compiler
├── LICENSE                     # GNU AGPL-3.0 License
└── README.md
```

---

## 🚀 Quick Start

### 1. Flash the Microcontroller
1. Connect your **STM32G030F6P6** board via ST-Link or UART bootloader.
2. Flash the runtime firmware from the `stm32g030f6p6/` folder onto the MCU.

### 2. Launch the IDE
Ensure **Java (OpenJDK 11 or newer)** is installed on your PC (Windows, Linux, or macOS), then run from the root directory:
```bash
java -jar 3osheet.jar
```

### 3. Open & Run an Example
1. In **3o|||sheet IDE**, open any `.xml` project from `wia32_ladder_example/` (e.g., `Blink_TON.xml`).
2. In the project settings, set the compiler path to `asm-compiler.jar` located in the root folder.
3. Select your serial port (UART/USB-TTL) and connect to the PLC.
4. Click **Compile & Download** to upload the bytecode to the microcontroller, then enable **Online Monitoring** mode to inspect live variables and I/O states.

---

## 🧩 Included Examples Overview

| Project File | OS Scheduler | Key Features Demonstrated |
| :--- | :--- | :--- |
| **`Blink_TON.xml`** | Scan Cycle (`os.scan`) | `TON` timers, `CTU` counter, `TRG` edge trigger, UART `SEND` formatting, and `MODB_MST` Modbus RTU master communication. |
| **`WIA32F6P6.xml`** | Preemptive RTOS (`os.rtos`) | Multi-tasking (`Main` 2 ms priority 1 + background task), complex ladder branching, custom `typedef` structures, and multi-level nested `@FUNC` / `@CALL` routines. |
| **`WIA32F6P6_ModbusRtc_lite.xml`** | Scan Cycle (`os.scan`) | Hardware `CLK` (Real-Time Clock), `SCH` weekly event scheduler, `GETB`/`MSKANY` bit manipulation, Modbus aligned registers, and HMI visualization using `Libs.xml`. |

---

## 🔗 Related Repositories

* **[WIA32_PLC_G030F6P6](https://github.com)** — Microcontroller runtime & VM source code
* **[3osheetIDE](https://github.com)** — IDE source code
* **[wia32-asm](https://github.com)** — Compiler source code

---

## 📄 License

This project is licensed under the **GNU Affero General Public License v3.0 (AGPL-3.0)** — see the [LICENSE](LICENSE) file for details.
