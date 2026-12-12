// expect: cannot convert value of type 'String' to expected argument type 'FieldValue<String>'
import App
import Axton
import Foundation
// A nullable update field takes `.value("x")`, not a bare string.
let update = ItemUpdate(id: UUID(), text: "x")
