workspace {
    model {
        a = softwareSystem "A" {
            w = container "W"
        }
        b = softwareSystem "B"
        w -> b
        deploymentEnvironment "Live" {
            deploymentNode "N" {
                instanceOf w
                instanceOf b
            }
            deploymentNode "M" "" "" "" 0
        }
    }
}
