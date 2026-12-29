// Ponte verso il clang contenuto in libToolchainKit.a (la libreria lo include perché serve all'importatore di Swift).
//
// ToolchainKit non distribuisce gli header C++ di LLVM, quindi qui sono dichiarate solo le poche funzioni usate, con gli
// stessi nomi e tipi: se una cambiasse firma, il collegamento dell'app fallirebbe. Gli oggetti di cui serve solo lo spazio sono
// blocchi opachi più grandi del vero; `abi-check.cpp` confronta dimensioni e disposizione con gli header di
// swiftlang/llvm-project al commit indicato in deps.json. Va ripetuto quando si aggiorna ToolchainKit.
#include "ClangShim.h"

#include <atomic>
#include <cstddef>
#include <fcntl.h>
#include <memory>
#include <mutex>
#include <pthread.h>
#include <string>
#include <unistd.h>
#include <vector>

#include "ClangABI.h"

extern "C" {
void LLVMInitializeAArch64TargetInfo(void);
void LLVMInitializeAArch64Target(void);
void LLVMInitializeAArch64TargetMC(void);
void LLVMInitializeAArch64AsmPrinter(void);
void LLVMInitializeAArch64AsmParser(void);
}

namespace {

constexpr int kSetupError = 127;
// Lo stack predefinito dei thread secondari (512 KB) non basta: clang ne vuole 8 MB.
constexpr size_t kStackBytes = 16u << 20;

/// Riceve l'invocazione già tradotta dal driver ed esegue il compilatore, come `clang -cc1`.
class RunCompiler final : public clang::tooling::ToolAction {
public:
  bool runInvocation(std::shared_ptr<clang::CompilerInvocation> invocation, clang::FileManager *,
                     std::shared_ptr<clang::PCHContainerOperations> containers,
                     clang::DiagnosticConsumer *diagnostics) override {
    clang::CompilerInstance compiler(std::move(invocation), std::move(containers), nullptr);
    compiler.createVirtualFileSystem(llvm::vfs::getRealFileSystem(), diagnostics);
    compiler.createDiagnostics(diagnostics, /*ShouldOwnClient=*/false);
    return clang::ExecuteCompilerInvocation(&compiler);
  }
};

/// Opzioni di stampa comuni a tutti i thread: vengono solo lette.
clang::DiagnosticOptions &printing() {
  static clang::DiagnosticOptions *options = [] {
    static const char *const arguments[] = {"clang", "-fno-color-diagnostics"};
    return clang::CreateAndPopulateDiagOpts({arguments, 2}).pointer;
  }();
  return *options;
}

/// I formati di file dei moduli: solo letti, quindi uno per tutti i thread. Non si distrugge mai, perché la libreria per
/// iPhone non contiene il distruttore. Il rilascio ha un tipo proprio: `make_shared` creerebbe simboli omonimi di quelli della libreria.
std::shared_ptr<clang::PCHContainerOperations> containers() {
  static auto *shared = new clang::PCHContainerOperations;
  return {shared, [](clang::PCHContainerOperations *) {}};
}

int compile(const odc_clang_job &job) {
  int log = open(job.logPath, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
  if (log < 0)
    return kSetupError;
  llvm::raw_fd_ostream stream(log, /*shouldClose=*/true, /*unbuffered=*/false, llvm::raw_ostream::OStreamKind::OK_OStream);
  clang::TextDiagnosticPrinter printer(*reinterpret_cast<llvm::raw_ostream *>(&stream), printing(), false);

  std::vector<std::string> arguments{"clang"};
  arguments.insert(arguments.end(), job.argv, job.argv + job.argc);

  clang::FileManager files(clang::FileSystemOptions{}, llvm::vfs::getRealFileSystem());
  RunCompiler action;
  clang::tooling::ToolInvocation tool(std::move(arguments), &action, &files, containers());
  tool.DiagConsumer = reinterpret_cast<clang::DiagnosticConsumer *>(&printer);
  return tool.run() ? 0 : 1;
}

struct Queue {
  odc_clang_job *jobs;
  int count;
  std::atomic<int> next{0};
};

void *work(void *context) {
  auto *queue = static_cast<Queue *>(context);
  for (int i; (i = queue->next.fetch_add(1)) < queue->count;)
    queue->jobs[i].result = compile(queue->jobs[i]);
  return nullptr;
}

} // namespace

extern "C" void odc_clang(odc_clang_job *jobs, int count, int threads) {
  static std::once_flag once;
  std::call_once(once, [] {
    LLVMInitializeAArch64TargetInfo();
    LLVMInitializeAArch64Target();
    LLVMInitializeAArch64TargetMC();
    LLVMInitializeAArch64AsmPrinter();
    LLVMInitializeAArch64AsmParser();
  });
  for (int i = 0; i < count; i++)
    jobs[i].result = kSetupError;

  Queue queue{jobs, count};
  pthread_attr_t attributes;
  pthread_attr_init(&attributes);
  pthread_attr_setstacksize(&attributes, kStackBytes);
#ifdef __APPLE__
  pthread_attr_set_qos_class_np(&attributes, QOS_CLASS_USER_INITIATED, 0);
#endif
  std::vector<pthread_t> pool;
  for (int i = 0; i < threads && i < count; i++) {
    pthread_t thread;
    if (pthread_create(&thread, &attributes, work, &queue) == 0)
      pool.push_back(thread);
  }
  pthread_attr_destroy(&attributes);
  for (pthread_t thread : pool)
    pthread_join(thread, nullptr);
}
