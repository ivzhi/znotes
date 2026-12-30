workspace {
    model {
        !impliedRelationships com.structurizr.model.CreateImpliedRelationshipsUnlessSameRelationshipExistsStrategy
        a = softwareSystem "A" {
            a1 = container "A1" {
                a2 = component "A2"
            }
        }
        b = softwareSystem "B" {
            b1 = container "B1" {
                b2 = component "B2"
            }
        }
        a -> b "First"
        a2 -> b2 "First"
        a2 -> b2 "Second"
        !impliedRelationships false
        b2 -> a2 "Never"
        !impliedRelationships true
        b1 -> a1 "Once"
        b2 -> a1 "Twice"
    }
    views {
        systemLandscape one {
            include *
        }
        container a two {
            include *
        }
        component a1 three {
            include *
            include b1
        }
    }
}
