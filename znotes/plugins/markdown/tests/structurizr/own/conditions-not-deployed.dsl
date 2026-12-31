workspace {

    model {
        idle = softwareSystem "Idle"
        s = softwareSystem "S" {
            db = container "Db"
            c = container "C" {
                -> db "Reads"
            }
        }

        deploymentEnvironment "Live" {
            deploymentNode "Node" {
                containerInstance c
                containerInstance db
            }
        }
    }

    views {
        // Nothing runs `idle`, and after another condition that is no mistake.
        deployment s "Live" "both" {
            include *
            include "element.tag==X && idle"
        }
        deployment s "Live" "any" {
            include "element.type==ContainerInstance || idle"
        }
    }
}
