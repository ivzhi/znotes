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
    }
    views {
        dynamic * x {
            a -> b
            w -> b
        }
    }
}
