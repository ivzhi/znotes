workspace "Base" {
    !const TEAM "Team A"
    !var PLACE "Base"
    !impliedRelationships false

    model {
        properties {
            "structurizr.groupSeparator" "/"
        }
        archetypes {
            queue = container {
                technology "Queue"
                tag "Queue"
            }
        }
        user = person "User" "Of the base"
        shop = softwareSystem "Shop" {
            web = container "Web"
            db = container "DB" "Old" "SQL" "Old"
            web -> db "Reads"
        }
        user -> web "Uses"
        live = deploymentEnvironment "Live" {
            deploymentNode "Server" {
                webHere = containerInstance web
                dbHere = containerInstance db
            }
        }
    }

    views {
        systemLandscape all "Base view" {
            include *
        }
        systemLandscape tagged {
            include "element.tag==New"
            include user
        }
        container shop inside {
            include *
        }
        deployment shop live there {
            include *
        }
        dynamic shop steps {
            user -> web "First"
            web -> db
        }
        filtered inside exclude New less
        styles {
            element "Person" {
                shape person
            }
        }
        terminology {
            person "Actor"
        }
    }
}
