#if canImport(OnDeviceRun) && arch(arm64)
import Darwin
import Foundation
import OnDeviceRun
import Testing

/// Il codice arm64 che il sistema non lascia avviare gira lo stesso, letto un'istruzione alla volta.
/// Uno alla volta: ciò che l'esecutore sa di un programma in corso è di tutta l'app.
@Suite(.serialized) enum InsideTheApp {}

extension InsideTheApp { @Suite(.serialized) struct OnDeviceRunTests {
    /// `Fixtures/Esecutore/prova.c` compilato per arm64 e collegato a partire da 0x278.
    private static let code: [UInt32] = [
        0xb9400008, 0xb9400029, 0x4b090100, 0xd65f03c0, 0x5290d408, 0x72a00028, 0x9100c009, 0x5280002a, 0xb82a012b, 0x71000508, 0x54ffffc1, 0x528009a0, 0xd65f03c0, 0xd2800008, 0x1e22c021, 0x1e620002,
        0x1f410800, 0xfc686821, 0x1f410020, 0x91002108, 0xf100811f, 0x54ffff81, 0xd65f03c0, 0xa9bf7bfd, 0x910003fd, 0xf9401008, 0x52800560, 0xd63f0100, 0xd2800000, 0xa8c17bfd, 0xd65f03c0, 0xd10603ff,
        0xa9136ffc, 0xa9145ff8, 0xa91557f6, 0xa9164ff4, 0xa9177bfd, 0x9105c3fd, 0xaa0103f3, 0xaa0003f4, 0xd2800008, 0x52800009, 0x5290caea, 0x72a88dea, 0x52800cab, 0x9101a3ec, 0x5283dded, 0x9baa7d2e,
        0xd360fdce, 0x4b0e012f, 0x0b4f05ce, 0x53067dce, 0x1b0ba5ce, 0xb828698e, 0x0b0d0129, 0x91001108, 0xf103211f, 0x54fffec1, 0xf9400288, 0x10fff8a3, 0xd503201f, 0x9101a3f5, 0x9101a3e0, 0x52800641,
        0x52800082, 0xd63f0100, 0xd2800008, 0x52800036, 0x8b0802a9, 0xb940012a, 0xb9400529, 0x6b09015f, 0x1a96c3f6, 0x91001108, 0xf103111f, 0x54ffff21, 0xd2800017, 0xf90023ff, 0x910123f8, 0x10fff6b5,
        0xd503201f, 0xf9400a88, 0x8b170300, 0xd2800001, 0xaa1503e2, 0xaa1403e3, 0xd63f0100, 0x910022f7, 0xf10082ff, 0x54ffff01, 0xd2800015, 0x910123f7, 0xf9400e88, 0xf8756ae0, 0x910103e1, 0xd63f0100,
        0x910022b5, 0xf10082bf, 0x54ffff41, 0xd2800008, 0x910083e9, 0x9100050a, 0x1e630140, 0xfc287920, 0xaa0a03e8, 0xf100115f, 0x54ffff61, 0xf9400697, 0xf9401695, 0xf94023f8, 0xb9403294, 0x1e6f1000,
        0x1e209001, 0x910083e1, 0x52800060, 0x97ffff9a, 0xfd000fe0, 0xa900e3f4, 0xf90003f6, 0xaa1303e0, 0x52801901, 0xaa1503e2, 0xd63f02e0, 0xa9577bfd, 0xa9564ff4, 0xa95557f6, 0xa9545ff8, 0xa9536ffc,
        0x910603ff, 0xd65f03c0, 0xa9bf7bfd, 0x910003fd, 0xf9401008, 0x52800540, 0xd63f0100, 0x52800000, 0xa8c17bfd, 0xd65f03c0, 0xd10083ff, 0xa9017bfd, 0x910043fd, 0xaa0003e3, 0xf9400808, 0x10fff102,
        0xd503201f, 0x910023e0, 0xd2800001, 0xd63f0100, 0xb90007ff, 0xb94007e8, 0x11000508, 0xb90007e8, 0x17fffffd, 0xb9400000, 0xd65f03c0, 0xd4200020, 0xa9bf7bfd, 0x910003fd, 0xf9400008, 0x10ffec23,
        0xd503201f, 0x52800200, 0x528000a1, 0x52800082, 0xd63f0100, 0x52800020, 0xa8c17bfd, 0xd65f03c0, 0xa9be4ff4, 0xa9017bfd, 0x910043fd, 0xd2800013, 0xf1000814, 0x540000e3, 0xd1000400, 0x97fffff9,
        0x8b000273, 0xaa1403e0, 0xf1000814, 0x54ffff62, 0x8b130000, 0xa9417bfd, 0xa8c24ff4, 0xd65f03c0,
    ]
    private static let start = 0x278
    private static let functions = ["program": 0x2f4, "leaves": 0x480, "leavesThread": 0x4a0, "crash": 0x4dc, "trap": 0x4e4, "nativeCrash": 0x4e8, "fib": 0x518]

    /// Il codice sta in una copia che non si esegue, e al suo posto ci sono le pagine firmate dell'app: solo così un iPhone lascia entrare.
    private static let base: UnsafeMutableRawPointer = {
        let size = Int(getpagesize()), page = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)!
        let copy = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)!
        code.withUnsafeBytes { copy.advanced(by: start).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        #expect(odrun_cover(page, size) && odrun_add_code(page, size, copy, nil))
        return page
    }()

    private final class Table {
        let memory = UnsafeMutablePointer<UInt64>.allocate(capacity: 7), pattern = strdup("%d %d %d %.3f")!
        init() {
            let system = UnsafeMutableRawPointer(bitPattern: -2)
            for (index, name) in ["qsort", "snprintf", "pthread_create", "pthread_join"].enumerated() { memory[index] = UInt64(UInt(bitPattern: dlsym(system, name))) }
            let quit: @convention(c) (Int32) -> Void = { odrun_exit($0) }
            memory[4] = UInt64(UInt(bitPattern: unsafeBitCast(quit, to: UnsafeRawPointer.self)))
            memory[5] = UInt64(UInt(bitPattern: pattern))
            memory[6] = 0
        }
        deinit { memory.deallocate(); free(pattern) }
        var address: UInt64 { UInt64(UInt(bitPattern: memory)) }
    }

    private func call(_ name: String, _ arguments: UInt64...) -> odrun_result { odrun_call(Self.base.advanced(by: Self.functions[name]!), arguments, Int32(arguments.count)) }
    private func message(_ result: odrun_result) -> String { withUnsafeBytes(of: result.message) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }

    @Test func runsUnsignedCode() {
        #expect(odrun_is_available())
        let start = Date(), result = call("fib", 25)
        #expect(result.status == 0 && result.x.0 == 75025)
        print("ONDEVICE esecutore: fib(25) in \(Date().timeIntervalSince(start)) secondi")
    }

    /// Il sistema richiama funzioni del programma, anche da altri thread.
    @Test func worksWithTheSystem() {
        let table = Table(), out = UnsafeMutablePointer<CChar>.allocate(capacity: 200)
        defer { out.deallocate() }
        let result = call("program", table.address, UInt64(UInt(bitPattern: out)))
        #expect(result.status == 0, "\(message(result))")
        #expect(String(cString: out) == "1 400000 77 36.750")
    }

    @Test func leavingEndsOnlyTheProgram() {
        let table = Table()
        for (name, code) in [("leaves", 42), ("leavesThread", 43)] { let result = call(name, table.address); #expect(result.status == 1 && result.code == Int32(code), "\(name)") }
        odrun_stop = 0
    }

    @Test func errorsDoNotCloseTheApp() {
        let table = Table()
        for (name, argument) in [("crash", 8), ("trap", 0), ("nativeCrash", table.address)] {
            let result = call(name, argument)
            #expect(result.status == 2 && !message(result).isEmpty, "\(name)")
        }
        #expect(call("fib", 10).x.0 == 55)
    }

    /// Chi salta al codice trova istruzioni non valide ma eseguibili: un iPhone chiuderebbe l'app a chi entra in un altro modo.
    @Test func entersThroughSignedPages() {
        let risky = odrun_risky(), table = Table(), out = UnsafeMutablePointer<CChar>.allocate(capacity: 200)
        defer { out.deallocate() }
        #expect(call("program", table.address, UInt64(UInt(bitPattern: out))).status == 0)
        #expect(odrun_risky() == risky)
        var info = vm_region_basic_info_64(), size = vm_size_t(0), count = mach_msg_type_number_t(MemoryLayout<vm_region_basic_info_64>.size / 4), object = mach_port_t(0), address = vm_address_t(bitPattern: Self.base)
        let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { vm_region_64(mach_task_self_, &address, &size, VM_REGION_BASIC_INFO_64, $0, &count, &object) } }
        #expect(result == KERN_SUCCESS && address == vm_address_t(bitPattern: Self.base) && info.protection == VM_PROT_READ | VM_PROT_EXECUTE)
        // Una funzione che manca si riconosce anche quando la chiama il sistema.
        let missing = odrun_missing("_non_c_e")!
        let answer = odrun_call(missing, [], 0)
        #expect(answer.status == 2 && message(answer).contains("_non_c_e"), "\(message(answer))")
    }
} }
#endif
