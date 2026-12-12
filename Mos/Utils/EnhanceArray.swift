//
//  EnhanceArray.swift
//  Mos
//  增强数组, 使用内置字典便于快速查找
//  Created by Caldis on 2019/3/27.
//  Copyright © 2019 Caldis. All rights reserved.
//

import Foundation

class EnhanceArray<T:Codable> {

    private var array: [T]! {
        didSet {
            updateDictionary()
            observer()
        }
    }
    private var dictionary = [String: Int]()
    private var dictionaryKey: String!
    private var keyExtractor: ((T) -> String)?
    private var uniqueKey = false
    private var observer = {()}

    public init(
        withArray targetArray: [T] = [],
        matchKey targetDictionaryKey: String = "identity",
        keyExtractor: ((T) -> String)? = nil,
        uniqueKey: Bool = false,
        forObserver observerHandler: @escaping ()->Void = {()}
    ) {
        self.keyExtractor = keyExtractor
        self.uniqueKey = uniqueKey
        setInitData(targetDictionaryKey, targetArray)
        observer = observerHandler
    }
    public init(
        withData targetData: Data,
        matchKey targetDictionaryKey: String = "identity",
        keyExtractor: ((T) -> String)? = nil,
        uniqueKey: Bool = false,
        forObserver observerHandler: @escaping ()->Void = {()}
    ) throws {
        self.keyExtractor = keyExtractor
        self.uniqueKey = uniqueKey
        let decoder = JSONDecoder()
        let targetArray = try decoder.decode([T].self, from: targetData)
        setInitData(targetDictionaryKey, targetArray)
        observer = observerHandler
    }
}

/**
 * 接口
 **/
extension EnhanceArray {
    // 属性
    var count: Int {
        get {
            return array.count
        }
    }
    var allElements: [T] {
        return array
    }
    // 获取值
    public func get(by key: String?) -> T? {
        guard let validKey = key, let index = dictionary[validKey] else { return nil }
        return array[index]
    }
    public func get(by index: Int?) -> T? {
        guard let validIndex = index, validIndex >= 0, validIndex < array.count else { return nil }
        return array[validIndex]
    }
    // 更新值
    public func set(by key: String, of item: T) -> EnhanceArray {
        if let index = dictionary[key] {
            array[index] = item
        }
        return self
    }
    public func set(by index: Int, of item: T) -> EnhanceArray {
        array[index] = item
        return self
    }
    public func append(_ item: T) {
        if uniqueKey, let key = extractKey(from: item), let existingIndex = dictionary[key] {
            array[existingIndex] = item
            return
        }
        array.append(item)
    }
    public func upsert(_ item: T) {
        if let key = extractKey(from: item), let existingIndex = dictionary[key] {
            array[existingIndex] = item
            return
        }
        array.append(item)
    }
    // 删除值
    public func remove(from key: String) {
        if let index = dictionary[key] {
            array.remove(at: index)
        }
    }
    public func remove(at index: Int) {
        array.remove(at: index)
    }
    // 获取 JSON 数据
    public func json() -> Data? {
        let encoder = JSONEncoder()
        do {
            return try encoder.encode(array)
        } catch {
            NSLog("Failed to encode array to JSON: \(error)")
            return nil
        }
    }
    // 更新内部数据
    public func update() {
        updateDictionary()
    }
}

/**
 * 工具
 **/
extension EnhanceArray {
    // 为了触发 didSet
    // 直接在 init 处初始化不会调用 didSet
    private func setInitData(_ targetDictionaryKey: String, _ targetArray: [T]) {
        dictionaryKey = targetDictionaryKey
        if uniqueKey {
            array = deduplicatedKeepingLast(targetArray)
        } else {
            array = targetArray
        }
    }

    private func deduplicatedKeepingLast(_ items: [T]) -> [T] {
        var lastIndexByKey: [String: Int] = [:]
        for (index, item) in items.enumerated() {
            if let key = extractKey(from: item) {
                lastIndexByKey[key] = index
            }
        }
        var result: [T] = []
        result.reserveCapacity(items.count)
        for (index, item) in items.enumerated() {
            if let key = extractKey(from: item) {
                if lastIndexByKey[key] == index {
                    result.append(item)
                }
            } else {
                result.append(item)
            }
        }
        return result
    }

    private func extractKey(from item: T) -> String? {
        if let keyExtractor {
            return keyExtractor(item)
        }
        let mirror = Mirror(reflecting: item)
        for property in mirror.children {
            if let targetPropertyKey = property.label, targetPropertyKey == dictionaryKey {
                guard let targetPropertyValue = property.value as? String else {
                    fatalError("Property of \(String(describing: dictionaryKey)) in EnhanceArray must be String Type")
                }
                return targetPropertyValue
            }
        }
        return nil
    }

    // 更新
    private func updateDictionary() {
        var nextDic = [String: Int]()
        nextDic.reserveCapacity(array.count)
        for (index, item) in array.enumerated() {
            if let key = extractKey(from: item) {
                nextDic[key] = index
            }
        }
        dictionary = nextDic
    }
}
