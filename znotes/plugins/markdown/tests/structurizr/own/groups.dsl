workspace {
    model {
        properties {
            "structurizr.groupSeparator" "."
        }
        outer = group "Outer" {
            a = softwareSystem "A"
            inner = group "Inner" {
                b = softwareSystem "B"
                c = person "C"
                m = element "M"
            }
        }
        d = softwareSystem "D"
        a -> b
        c -> d
        d -> a
        m -> a
    }
    views {
        systemLandscape one {
            include outer
        }
        systemLandscape two {
            include *
            exclude inner
        }
        systemLandscape three {
            include d
            include "->inner->"
        }
    }
}
