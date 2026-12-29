// Non fa parte dell'app. Confronta ClangABI.h con gli header veri; va compilato (basta `-fsyntax-only`) dopo ogni aggiornamento
// di ToolchainKit, con le cartelle `include` di llvm e clang, sorgenti e generate da tablegen, del commit in deps.json:
//   clang++ -std=c++17 -fno-rtti -fno-access-control -fsyntax-only -I<llvm>/include -I<clang>/include -I<build>/include -I<build>/tools/clang/include abi-check.cpp
#include <memory>
#include <string>
#include <vector>
#include "clang/Frontend/CompilerInstance.h"
#include "clang/Frontend/TextDiagnosticPrinter.h"
#include "clang/Frontend/Utils.h"
#include "clang/FrontendTool/Utils.h"
#include "clang/Tooling/Tooling.h"
#include "llvm/Support/VirtualFileSystem.h"
#include "llvm/Support/raw_ostream.h"

#define ODC_SIZES_ONLY
#include "ClangABI.h"

// Il margine copre le differenze tra la libreria standard usata qui e quella di Apple.
#define FITS(type, size) static_assert(sizeof(type) * 3 / 2 <= odc::size && alignof(type) <= 16, #type)
FITS(clang::CompilerInstance, kCompilerInstance);
FITS(clang::FileManager, kFileManager);
FITS(clang::PCHContainerOperations, kContainers);
FITS(clang::TextDiagnosticPrinter, kPrinter);
FITS(llvm::raw_fd_ostream, kStream);

struct Invocation {
  std::vector<std::string> CommandLine;
  void *Action;
  bool OwnsAction;
  void *Files;
  std::shared_ptr<int> PCHContainerOps;
  void *DiagConsumer;
  void *DiagOpts;
};
static_assert(sizeof(Invocation) == sizeof(clang::tooling::ToolInvocation));
static_assert(offsetof(Invocation, DiagConsumer) == offsetof(clang::tooling::ToolInvocation, DiagConsumer));
static_assert(sizeof(clang::FileSystemOptions) == sizeof(std::string));
static_assert(sizeof(llvm::IntrusiveRefCntPtr<llvm::vfs::FileSystem>) == sizeof(void *));
static_assert(sizeof(llvm::ArrayRef<const char *>) == 2 * sizeof(void *));
static_assert((int)llvm::raw_ostream::OStreamKind::OK_OStream == 0);

// Le firme, comprese quelle che il nome del simbolo non descrive (i tipi restituiti).
llvm::IntrusiveRefCntPtr<llvm::vfs::FileSystem> (*files)() = &llvm::vfs::getRealFileSystem;
std::unique_ptr<clang::DiagnosticOptions> (*options)(llvm::ArrayRef<const char *>) = &clang::CreateAndPopulateDiagOpts;
bool (*execute)(clang::CompilerInstance *) = &clang::ExecuteCompilerInvocation;
bool (clang::tooling::ToolInvocation::*run)() = &clang::tooling::ToolInvocation::run;
void (clang::CompilerInstance::*fileSystem)(llvm::IntrusiveRefCntPtr<llvm::vfs::FileSystem>, clang::DiagnosticConsumer *) = &clang::CompilerInstance::createVirtualFileSystem;
void (clang::CompilerInstance::*diagnostics)(clang::DiagnosticConsumer *, bool) = &clang::CompilerInstance::createDiagnostics;
// Un solo metodo virtuale dopo il distruttore: la tabella virtuale di `RunCompiler` ha la stessa forma.
struct Action final : clang::tooling::ToolAction {
  bool runInvocation(std::shared_ptr<clang::CompilerInvocation>, clang::FileManager *, std::shared_ptr<clang::PCHContainerOperations>, clang::DiagnosticConsumer *) override { return true; }
};
static_assert(sizeof(Action) == sizeof(void *));
