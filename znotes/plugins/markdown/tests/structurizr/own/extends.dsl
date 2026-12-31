!const TEAM "Before"
workspace extends extends-base.dsl {
    !var PLACE "Child"

    model {
        user = person "User" "Of the child" "New"
        bank = softwareSystem "Bank" "${TEAM} ${PLACE}"
        !element shop {
            jobs = queue "Jobs"
            db = container "DB" "" "" "New"
        }
        web -> bank "Pays"
        web -> jobs "Puts"
        db -> web "Tells"
        !element live {
            web -/> db {
                web -> jobs
            }
            deploymentNode "Other" {
                containerInstance jobs
            }
        }
    }

    views {
        systemLandscape {
            include *
        }
        container shop {
            include *
        }
        deployment shop live {
            include *
        }
        filtered inside include New own
        filtered all exclude New rest
    }
}
