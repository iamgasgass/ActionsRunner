import Foundation

/// Un oggetto di un file `.nib`: una classe e i suoi valori, nell'ordine in cui si scrivono.
final class NibObject {
    var type: String
    private(set) var values: [(key: String, value: NibValue)] = []

    init(_ type: String, _ values: [(String, NibValue)] = []) { self.type = type; for (key, value) in values { self[key] = value } }

    subscript(key: String) -> NibValue? {
        get { values.first { $0.key == key }?.value }
        set {
            if let index = values.firstIndex(where: { $0.key == key }) { if let newValue { values[index].value = newValue } else { values.remove(at: index) } } else if let newValue { values.append((key, newValue)) }
        }
    }
    /// Negli elenchi la stessa chiave si ripete.
    func append(_ key: String, _ value: NibValue) { values.append((key, value)) }
}

enum NibValue {
    case integer(Int), bool(Bool), float(Float), double(Double), data(Data), object(NibObject), null

    /// Punti, dimensioni e rettangoli: un byte per il tipo e poi i numeri.
    static func doubles(_ numbers: [Double]) -> NibValue { .data(numbers.reduce(into: Data([7])) { data, number in withUnsafeBytes(of: number.bitPattern.littleEndian) { data.append(contentsOf: $0) } }) }
    static func string(_ text: String) -> NibValue { .object(NibObject("NSString", [("NS.bytes", .data(Data(text.utf8)))])) }
    static func number(_ number: Int) -> NibValue { .object(NibObject("NSNumber", [("NS.intval", .integer(number))])) }
    static func array(_ items: [NibObject], mutable: Bool = false) -> NibValue {
        let list = NibObject(mutable ? "NSMutableArray" : "NSArray", [("NSInlinedValue", .bool(true))])
        for item in items { list.append(NibArchive.item, .object(item)) }
        return .object(list)
    }
    static func dictionary(_ items: [(NibValue, NibValue)], mutable: Bool = false) -> NibValue {
        let list = NibObject(mutable ? "NSMutableDictionary" : "NSDictionary", [("NSInlinedValue", .bool(true))])
        for (key, value) in items { list.append(NibArchive.item, key); list.append(NibArchive.item, value) }
        return .object(list)
    }
}

/// Il formato in cui UIKit legge le interfacce compilate.
enum NibArchive {
    static let item = "UINibEncoderEmptyKey"
    private static let magic = Data("NIBArchive".utf8)

    /// `fallbacks`: per le classi nuove, quelle da usare sui sistemi che non le hanno.
    static func write(_ root: NibObject, fallbacks: [String: [String]] = [:]) -> Data {
        var objects: [NibObject] = [root], numbers = [ObjectIdentifier(root): 0], next = 0
        while next < objects.count {
            for case .object(let object) in objects[next].values.map(\.value) where numbers[ObjectIdentifier(object)] == nil { numbers[ObjectIdentifier(object)] = objects.count; objects.append(object) }
            next += 1
        }
        var keys: [String] = [], keyNumbers: [String: Int] = [:], types: [String] = [], typeNumbers: [String: Int] = [:]
        func number(_ name: String, _ list: inout [String], _ known: inout [String: Int]) -> Int {
            if let found = known[name] { return found }
            known[name] = list.count
            list.append(name)
            return list.count - 1
        }
        var objectData = Data(), valueData = Data(), count = 0
        for object in objects {
            append(number(object.type, &types, &typeNumbers), to: &objectData)
            append(count, to: &objectData)
            append(object.values.count, to: &objectData)
            count += object.values.count
            for (key, value) in object.values {
                append(number(key, &keys, &keyNumbers), to: &valueData)
                switch value {
                case .integer(let number):
                    if let small = Int8(exactly: number) { valueData.append(0); raw(small, to: &valueData) } else if let medium = Int16(exactly: number) { valueData.append(1); raw(medium, to: &valueData) } else if let large = Int32(exactly: number) { valueData.append(2); raw(large, to: &valueData) } else { valueData.append(3); raw(Int64(number), to: &valueData) }
                case .bool(let isTrue): valueData.append(isTrue ? 5 : 4)
                case .float(let number): valueData.append(6); raw(number.bitPattern, to: &valueData)
                case .double(let number): valueData.append(7); raw(number.bitPattern, to: &valueData)
                case .data(let data): valueData.append(8); append(data.count, to: &valueData); valueData.append(data)
                case .null: valueData.append(9)
                case .object(let object): valueData.append(10); raw(UInt32(numbers[ObjectIdentifier(object)]!), to: &valueData)
                }
            }
        }
        // I nomi delle classi da usare in alternativa vanno anche loro nell'elenco.
        var next2 = 0
        while next2 < types.count { for name in fallbacks[types[next2]] ?? [] { _ = number(name, &types, &typeNumbers) }; next2 += 1 }
        var keyData = Data(), typeData = Data()
        for key in keys { append(key.utf8.count, to: &keyData); keyData.append(contentsOf: key.utf8) }
        for type in types {
            let others = fallbacks[type] ?? []
            append(type.utf8.count + 1, to: &typeData)
            append(others.count, to: &typeData)
            for name in others { raw(Int32(typeNumbers[name]!), to: &typeData) }
            typeData.append(contentsOf: type.utf8)
            typeData.append(0)
        }
        var out = magic, offset = magic.count + 40
        raw(UInt32(1), to: &out)
        raw(UInt32(10), to: &out)
        for (count, data) in [(objects.count, objectData), (keys.count, keyData), (count, valueData), (types.count, typeData)] {
            raw(UInt32(count), to: &out)
            raw(UInt32(offset), to: &out)
            offset += data.count
        }
        return out + objectData + keyData + valueData + typeData
    }

    private static func raw<T: FixedWidthInteger>(_ number: T, to data: inout Data) { withUnsafeBytes(of: number.littleEndian) { data.append(contentsOf: $0) } }
    /// Sette bit alla volta: l'ultimo byte ha il bit più alto.
    private static func append(_ number: Int, to data: inout Data) {
        var number = number
        while number > 127 { data.append(UInt8(number & 127)); number >>= 7 }
        data.append(UInt8(number) | 128)
    }
}
