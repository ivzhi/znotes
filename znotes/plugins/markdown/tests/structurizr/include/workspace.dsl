workspace "Included" {
    !const DIR shared
    !var NAME First
    model {
        properties {
            !include shared/properties.txt
        }
        !include people
        group "Outer" {
            !include ${DIR}/system.dsl
        }
        !var NAME Second
        !include shared/system.dsl
        b = softwareSystem "Bank"
        ann -> b "Pays"
    }
    !include shared/views.dsl
        systemLandscape again {
            include *
        }
    }
}
