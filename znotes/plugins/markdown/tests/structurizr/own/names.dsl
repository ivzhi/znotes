/* Views without keys, titles, equal names, "quotes" and
   several lines */
workspace "Names \"in\" quotes" {
    !const LEVEL "two"
    !var WORD "first ${LEVEL}"
    !var WORD "${WORD} and second"
    !const LINES "one\ntwo"

    model {
        !identifiers hierarchical
        a = softwareSystem "A ${WORD}" "${LINES} ${NOBODY}" {
            b = container "B" {
                c = component "C"
                d = component "D" "" "" "Tag one, Tag two"
                c -> d "In"
            }
            other = container "Other" {
                c = component "C"
                -> b.c "Across"
            }
            b.d -> other "Back" \
                "HTTP"
        }
        z = softwareSystem "Z" {
            description """
                Several
                  lines
                """
        }
        a.b.c -> z "Out"
        z -> a.other.c "Again"
        !element a.b {
            technology "Added"
            tags "Later" "And later"
        }
    }

    views {
        container a {
            include *
            title "Containers of A"
            description "It has a title"
        }
        container a {
            include *
        }
        component a.b {
            include *
            autoLayout lr
        }
        component a.other other "With a key" {
            include *
            default
        }
        systemLandscape {
            include a z
        }
    }
}
