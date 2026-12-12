// expect: missing argument for parameter 'kind'
import App
import Axton
import Foundation
// A create must give every field without a schema default.
let create = ItemCreate(day: "d", text: nil)
