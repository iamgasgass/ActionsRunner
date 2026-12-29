// Dichiarazioni minime delle classi di clang e LLVM usate da ClangShim.cpp. Vedi il commento lì e `abi-check.cpp`.
#pragma once

#include <cstddef>
#include <memory>
#include <string>
#include <vector>

// Le funzioni definite qui non devono sostituire le omonime della libreria al momento del collegamento.
#define ODC_LOCAL __attribute__((internal_linkage)) inline

namespace odc {
// Spazio riservato agli oggetti opachi, in byte.
constexpr size_t kCompilerInstance = 4096, kFileManager = 2048, kContainers = 512, kPrinter = 512, kStream = 512;
template <size_t Size> struct alignas(16) Storage { unsigned char bytes[Size]; };
} // namespace odc

#ifndef ODC_SIZES_ONLY

namespace llvm {

template <typename T> class ArrayRef {
public:
  const T *Data;
  size_t Length;
  ODC_LOCAL ArrayRef(const T *data, size_t length) : Data(data), Length(length) {}
};

/// Il distruttore non rilascia nulla: qui passa solo il file system reale, che vive quanto il processo.
template <typename T> class IntrusiveRefCntPtr {
public:
  T *Obj;
  ODC_LOCAL IntrusiveRefCntPtr(IntrusiveRefCntPtr &&other) : Obj(other.Obj) { other.Obj = nullptr; }
  ODC_LOCAL ~IntrusiveRefCntPtr() {}
};

namespace vfs {
class FileSystem;
IntrusiveRefCntPtr<FileSystem> getRealFileSystem();
} // namespace vfs

class raw_ostream {
public:
  enum class OStreamKind { OK_OStream, OK_FDStream };
};

class raw_fd_ostream {
  odc::Storage<odc::kStream> storage;

public:
  raw_fd_ostream(int fd, bool shouldClose, bool unbuffered, raw_ostream::OStreamKind kind);
  ~raw_fd_ostream();
};

} // namespace llvm

namespace clang {

class CompilerInvocation;
class DiagnosticConsumer;
class ModuleCache;

/// Mai distrutto da qui: l'unico oggetto vive quanto il processo.
class DiagnosticOptions {};
/// Fa le veci di `std::unique_ptr<DiagnosticOptions>`, che ha la stessa forma ma il cui distruttore vorrebbe la classe completa.
struct OwnedDiagnosticOptions {
  DiagnosticOptions *pointer;
  ODC_LOCAL ~OwnedDiagnosticOptions() {}
};
OwnedDiagnosticOptions CreateAndPopulateDiagOpts(llvm::ArrayRef<const char *> arguments);

class TextDiagnosticPrinter {
  odc::Storage<odc::kPrinter> storage;

public:
  TextDiagnosticPrinter(llvm::raw_ostream &stream, DiagnosticOptions &options, bool ownsStream);
  ~TextDiagnosticPrinter();
};

class FileSystemOptions {
public:
  std::string WorkingDir;
};

class FileManager {
  odc::Storage<odc::kFileManager> storage;

public:
  FileManager(const FileSystemOptions &options, llvm::IntrusiveRefCntPtr<llvm::vfs::FileSystem> files);
  ~FileManager();
};

class PCHContainerOperations {
  odc::Storage<odc::kContainers> storage;

public:
  PCHContainerOperations();
  ~PCHContainerOperations();
};

class CompilerInstance {
  odc::Storage<odc::kCompilerInstance> storage;

public:
  CompilerInstance(std::shared_ptr<CompilerInvocation> invocation, std::shared_ptr<PCHContainerOperations> containers,
                   ModuleCache *cache);
  ~CompilerInstance();
  void createVirtualFileSystem(llvm::IntrusiveRefCntPtr<llvm::vfs::FileSystem> base, DiagnosticConsumer *consumer);
  void createDiagnostics(DiagnosticConsumer *client, bool ShouldOwnClient);
};

bool ExecuteCompilerInvocation(CompilerInstance *compiler);

namespace tooling {

class ToolAction {
public:
  virtual ~ToolAction();
  virtual bool runInvocation(std::shared_ptr<CompilerInvocation> invocation, FileManager *files,
                             std::shared_ptr<PCHContainerOperations> containers, DiagnosticConsumer *consumer) = 0;
};

class ToolInvocation {
public:
  ToolInvocation(std::vector<std::string> arguments, ToolAction *action, FileManager *files,
                 std::shared_ptr<PCHContainerOperations> containers);
  ~ToolInvocation();
  bool run();

  // Stessa disposizione della classe vera: serve scrivere DiagConsumer, il cui setter è inline.
  std::vector<std::string> CommandLine;
  ToolAction *Action;
  bool OwnsAction;
  FileManager *Files;
  std::shared_ptr<PCHContainerOperations> PCHContainerOps;
  DiagnosticConsumer *DiagConsumer;
  DiagnosticOptions *DiagOpts;
};

} // namespace tooling
} // namespace clang

#endif
