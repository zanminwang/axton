// expect: 'nil' is not compatible with expected argument type 'FieldValue<String>'
import App
import Axton
import Foundation
// A nullable filter field is a FieldValue: `nil` does not say "omitted" or "null".
let filter = ItemFilter(text: nil)
