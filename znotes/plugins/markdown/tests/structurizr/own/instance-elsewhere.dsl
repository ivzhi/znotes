workspace {
    model {
        p = person "P"
        a = softwareSystem "A" {
            w = container "W"
        }
        b = softwareSystem "B"
        c = softwareSystem "C"
        a -> b
        w -> b
        deploymentEnvironment "Live" {
            deploymentNode "N" {
                instanceOf a
            }
        }
        deploymentEnvironment "Other" {
            deploymentNode "N" {
                instanceOf b
            }
        }
    }
    views {
        deployment * Live x {
            include *
            include b
            exclude b
            include "->b->"
        }
    }
}
