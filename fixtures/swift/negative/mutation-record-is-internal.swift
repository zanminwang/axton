// expect: initializer is inaccessible due to 'internal' protection level
import App
import Axton
import Foundation
// Encode-only types keep `record` to the generated module; a decode-only type keeps its init.
let output = AddItemOutput(record: [:])
