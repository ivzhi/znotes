workspace {
    model {
        a = softwareSystem "A" "" "Old,Both"
        b = softwareSystem "B" "" "New,Both"
        c = softwareSystem "C"
        a -> b "Is replaced" "" "Old"
        a -> c "Used" "" "Both"
        b -> c "Uses" "" "Both,New"
    }
    views {
        systemLandscape base "All of them" {
            include *
            autoLayout lr
            title "Everything"
        }
        filtered base include "Old, Both" before
        filtered base EXCLUDE Old after "Then" {
            title "After"
            description "Changed"
            default
        }
        filtered base exclude "Software System" nothing
        systemContext c other {
            include *
        }
        filtered other include "Element,Relationship"
    }
}
