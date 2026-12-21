//===--- silint_main.cpp - Run a program by interpreting its SIL ----------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2026 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//
//
// silint runs a Swift program by interpreting its SIL: `silint ARGS` is
// `swift-frontend -interpret-sil ARGS`, so the program's output goes to
// stdout and silint exits with the program's exit status. If ARGS give no
// SDK, silint finds one as `swift` does to run a script: SDKROOT, or for a
// macOS target the SDK that xcrun reports.
//
//===----------------------------------------------------------------------===//

#include "swift/FrontendTool/FrontendTool.h"
#include "swift/Option/Options.h"
#include "llvm/ADT/ArrayRef.h"
#include "llvm/ADT/SmallString.h"
#include "llvm/Option/ArgList.h"
#include "llvm/Option/OptTable.h"
#include "llvm/Support/FileSystem.h"
#include "llvm/Support/FileUtilities.h"
#include "llvm/Support/MemoryBuffer.h"
#include "llvm/Support/Process.h"
#include "llvm/Support/Program.h"
#include "llvm/TargetParser/Host.h"
#include "llvm/TargetParser/Triple.h"
#include <memory>
#include <optional>
#include <string>
#include <vector>

using namespace swift;

/// The path of the macOS SDK that xcrun reports, or none if there is no
/// xcrun or it fails.
static std::optional<std::string> macOSSDKFromXcrun() {
  llvm::ErrorOr<std::string> xcrun = llvm::sys::findProgramByName("xcrun");
  if (!xcrun)
    return std::nullopt;
  llvm::SmallString<128> outputPath;
  if (llvm::sys::fs::createTemporaryFile("silint-sdk", "txt", outputPath))
    return std::nullopt;
  llvm::FileRemover removeOutput(outputPath);
  // An empty path redirects to the null device.
  std::optional<llvm::StringRef> redirects[] = {
      llvm::StringRef(), llvm::StringRef(outputPath), llvm::StringRef()};
  llvm::StringRef arguments[] = {*xcrun, "--show-sdk-path", "--sdk", "macosx"};
  if (llvm::sys::ExecuteAndWait(*xcrun, arguments, /*Env=*/std::nullopt,
                                redirects) != 0)
    return std::nullopt;
  llvm::ErrorOr<std::unique_ptr<llvm::MemoryBuffer>> output =
      llvm::MemoryBuffer::getFile(outputPath);
  if (!output)
    return std::nullopt;
  llvm::StringRef path = (*output)->getBuffer().trim();
  if (path.empty())
    return std::nullopt;
  return path.str();
}

/// The SDK for arguments that give none: SDKROOT, or for a macOS target the
/// SDK that xcrun reports, as `swift` finds one to run a script. (The Clang
/// importer reads SDKROOT itself, but the frontend finds the SDK's Swift
/// modules, such as Darwin's overlay, only in the SDK given as -sdk.)
static std::optional<std::string>
defaultSDK(const llvm::opt::InputArgList &args) {
  if (std::optional<std::string> sdkroot =
          llvm::sys::Process::GetEnv("SDKROOT"))
    return sdkroot;
  llvm::Triple target(llvm::sys::getDefaultTargetTriple());
  if (const llvm::opt::Arg *arg = args.getLastArg(options::OPT_target))
    target = llvm::Triple(arg->getValue());
  if (target.isMacOSX())
    return macOSSDKFromXcrun();
  return std::nullopt;
}

int silint_main(ArrayRef<const char *> args, const char *argv0,
                void *mainAddr) {
  std::vector<const char *> frontendArgs = {"-interpret-sil"};
  frontendArgs.insert(frontendArgs.end(), args.begin(), args.end());

  // Only to look for an SDK and a target; the frontend reports any error in
  // the arguments.
  std::unique_ptr<llvm::opt::OptTable> table = createSwiftOptTable();
  unsigned missingIndex, missingCount;
  llvm::opt::InputArgList parsed = table->ParseArgs(
      args, missingIndex, missingCount, options::FrontendOption);
  std::optional<std::string> sdk;
  if (!parsed.hasArg(options::OPT_sdk))
    sdk = defaultSDK(parsed);
  if (sdk) {
    frontendArgs.push_back("-sdk");
    frontendArgs.push_back(sdk->c_str());
  }
  return performFrontend(frontendArgs, argv0, mainAddr);
}
