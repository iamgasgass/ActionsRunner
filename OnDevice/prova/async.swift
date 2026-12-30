import Foundation
actor Somma { var totale = 0; func piu(_ n: Int) { totale += n } }
let somma = Somma()
await withTaskGroup(of: Void.self) { gruppo in for n in 1...20 { gruppo.addTask { try? await Task.sleep(for: .milliseconds(1)); await somma.piu(n) } } }
print(await somma.totale)
