workspace {
    model {
        a = softwareSystem A
    }
    views {
        systemLandscape {
            include a
            include "->element.tag==Nothing->"
        }
    }
}
