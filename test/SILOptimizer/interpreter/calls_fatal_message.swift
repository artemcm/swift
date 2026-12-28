// RUN: %empty-directory(%t)
// RUN: split-file --leading-lines %s %t
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %t/empty.swift -module-name M -diagnostic-style llvm 2>&1 | %FileCheck %s --check-prefix=EMPTY -DTRAP_STATUS=%trap-status
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %t/message.swift -module-name M -diagnostic-style llvm 2>&1 | %FileCheck %s --check-prefix=MESSAGE -DTRAP_STATUS=%trap-status

// _assertionFailure with StaticString arguments traps with
// "<prefix>: <message>", and with the prefix alone when the message is
// empty, as the runtime prints it: native `swiftc -Onone` prints
// "here.swift:7: Fatal error" for empty.swift and "here.swift:7: Fatal
// error: boom" for message.swift (the interpreter leaves out the file and
// line). The function is declared here by its SIL name.

//--- empty.swift
@_silgen_name("$ss17_assertionFailure__4file4line5flagss5NeverOs12StaticStringV_A2HSus6UInt32VtF")
func assertionFailure(_ prefix: StaticString, _ message: StaticString, file: StaticString, line: UInt, flags: UInt32) -> Never

func stop(_ go: Bool) {
  if go { assertionFailure("Fatal error", "", file: "here.swift", line: 7, flags: 0) }
}

stop(true)

// EMPTY: empty.swift:[[@LINE-5]]:11: error: interpreted program trapped: Fatal error{{$}}
// EMPTY: exit status: [[TRAP_STATUS]]

//--- message.swift
@_silgen_name("$ss17_assertionFailure__4file4line5flagss5NeverOs12StaticStringV_A2HSus6UInt32VtF")
func assertionFailure(_ prefix: StaticString, _ message: StaticString, file: StaticString, line: UInt, flags: UInt32) -> Never

func stop(_ go: Bool) {
  if go { assertionFailure("Fatal error", "boom", file: "here.swift", line: 7, flags: 0) }
}

stop(true)

// MESSAGE: message.swift:[[@LINE-5]]:11: error: interpreted program trapped: Fatal error: boom{{$}}
// MESSAGE: exit status: [[TRAP_STATUS]]
