workspace "Views are made" {
    model {
        b = softwareSystem "Beta" {
            c = container "C" {
                p = component "P"
            }
        }
        a = softwareSystem "Alpha"
        p -> a "Uses"
        deploymentEnvironment "Two" {
            deploymentNode "N" {
                instanceOf c
                deploymentNode "M" {
                    instanceOf a
                    infrastructureNode "I"
                }
            }
        }
        deploymentEnvironment "One" {
            deploymentNode "N" {
                infrastructureNode "I"
            }
        }
        deploymentEnvironment "Empty" {
        }
        deploymentEnvironment "Bare" {
            deploymentNode "N"
        }
    }
}
