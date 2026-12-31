workspace {
    !identifiers hierarchical
    model {
        a = softwareSystem "A" {
            w = container "W"
            d = container "D"
            w -> d "Uses"
        }
        live = deploymentEnvironment "Live" {
            g = deploymentGroup "G"
            h = deploymentGroup "H"
            n = deploymentNode "N" {
                lb = infrastructureNode "LB"
                m = deploymentNode "M" {
                    w = instanceOf a.w "live.g"
                    -> lb "Near"
                }
                m.w -> lb "Down"
            }
            o = deploymentNode "O" {
                d = instanceOf a.d g
                e = instanceOf a.d h
            }
            n.m.w -> n.lb "Again"
            n -> o "Whole"
        }
        dev = deploymentEnvironment "Dev" {
            g = deploymentGroup "G"
            n = deploymentNode "N" {
                w = instanceOf a.w g
                d = instanceOf a.d g
            }
        }
        dev.n -> live.n "Goes to"
        !element live.n.m {
            tags "Late"
        }
    }
    views {
        deployment a live {
            include *
        }
        deployment a dev {
            include *
        }
        deployment a "Live" {
            include live.n.m.w live.o
        }
        deployment * dev {
            include *
            include live.n
        }
    }
}
