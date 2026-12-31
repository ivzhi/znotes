workspace "Conditions" {
    model {
        properties {
            structurizr.groupSeparator /
        }
        clerk = person "Clerk" "" "Staff"
        things = group "Things" {
            thing = element "Thing" "" "" "Metal"
            guest = person "Guest" {
                properties {
                    since 2020
                    since 2021
                }
            }
            ours = group "Ours" {
                shop = softwareSystem "Shop" {
                    properties {
                        owner "Team A"
                    }
                    back = group "Back" {
                        api = container "API" "" "Rust" "Back" {
                            orders = component "Orders" "" "Rust" "Core"
                            stock = component "Stock" "" "Go" "Core,Old"
                        }
                        db = container "Database" "" "SQL" "Back,Old" {
                            properties {
                                owner "Team B"
                                "a=b" "c==d"
                            }
                        }
                    }
                    web = container "Web" "" "JS"
                }
            }
            bank = softwareSystem "Bank" "" "Old"
        }
        // It stands in another group since, but it is still one of Things.
        group "Later" {
            !element bank {
            }
        }
        clerk -> web "Uses" "HTTPS" {
            properties {
                rate high
            }
        }
        guest -> web "Visits" "HTTPS" "Public"
        web -> orders "Calls"
        orders -> stock "Asks"
        pays = orders -> bank "Pays" "" "Public,Money"
        stock -> db "Reads"
        thing -> bank "Beeps"
        api -> db "Writes"

        live = deploymentEnvironment "Live" {
            deploymentNode "One" "" "Linux" {
                properties {
                    place here
                }
                infrastructureNode "Edge" "" "nginx" {
                    -> web "Routes"
                }
                rack = group "Rack" {
                    deploymentNode "Two" "" "BSD" {
                        containerInstance api {
                            properties {
                                place there
                            }
                        }
                        containerInstance web
                    }
                }
                containerInstance db
            }
            softwareNode = deploymentNode "Three" "" "Linux" {
                softwareSystemInstance bank
            }
        }
        deploymentEnvironment "Test" {
            deploymentNode "One" "" "Linux" {
                containerInstance api
                containerInstance db
            }
        }
    }
    views {
        component api byTechnology {
            include element.technology==Rust ELEMENT.TECHNOLOGY==JS
        }
        component api notTechnology {
            include element.technology!=Rust
            include clerk
        }
        component api technologyIsExact {
            include element.technology==rust orders
        }
        container shop byProperty {
            include "element.properties[owner]==Team B"
            include element.properties[since]==2021
        }
        container shop oldValue {
            include element.properties[since]==2020 web
        }
        container shop strangeProperty {
            include "element.properties[a=b]==c==d"
        }
        component api and {
            include "element.tag==Core && element.technology==Rust"
            include "element.tag==Old && element.type==Container"
        }
        component api or {
            include "element.technology==Go || element.type==Person"
        }
        component api onlyTwo {
            include "element.tag==Core && element.tag==Old && element.tag==Nothing"
        }
        component api onlyTwoOr {
            include "element.technology==Go || element.technology==Rust || element.type==Person"
        }
        component api andIsFirst {
            include bank
            include "element.technology==Rust || element.technology==Go && element.tag==Core"
        }
        component api orInside {
            include "element.tag==Core && element.technology==Rust || element.technology==Go"
            include bank
        }
        component api names {
            include "element.tag==Core && orders"
            include "element==stock || element==web"
            include "element.type==Person && nobody"
        }
        systemLandscape groups {
            include things
        }
        systemLandscape notGroup {
            include element!=things
        }
        systemLandscape innerGroup {
            include element==ours clerk
        }
        container shop aroundGroup {
            include "->back"
        }
        container shop fromGroup {
            include *
            exclude "back -> *"
            exclude "* -> back"
        }
        container shop toGroup {
            include web api db clerk
            exclude relationship.destination==back
        }
        component api sources {
            include *
            exclude "relationship.source==orders && relationship.tag==Public"
        }
        component api sourcesByCondition {
            include *
            exclude relationship.source==element.technology==Go
            exclude "relationship.destination==element.type==SoftwareSystem"
        }
        component api arrowOfConditions {
            include *
            exclude "element.tag==Core -> element.tag==Core"
        }
        component api firstTwoOfArrow {
            include *
            exclude "orders -> stock -> bank"
        }
        container shop relationProperty {
            include *
            exclude relationship.properties[rate]==high
        }
        systemLandscape impliedProperty {
            include *
            exclude relationship.properties[rate]==high
        }
        component api relationOr {
            include *
            exclude "relationship.tag==Money || relationship==pays"
        }
        component api mixed {
            include orders stock bank web
            exclude "relationship==* && relationship.destination==stock"
        }
        component api notCondition {
            include element!=element.tag==Core
        }
        component api couplingOfCondition {
            include "->element.technology==Go->"
        }
        deployment * live byTechnologyLive {
            include element.technology==Linux
        }
        deployment * live instancesByTechnology {
            include element.technology==SQL element.technology==nginx
        }
        deployment * live notTechnologyLive {
            include element.technology!=Linux
        }
        deployment * live byPropertyLive {
            include "element.properties[owner]==Team B" element.properties[place]==there
        }
        deployment * live couplingLive {
            include "->element.type==Container->"
        }
        deployment * live groupLive {
            include rack
        }
        deployment * live andLive {
            include "element.type==ContainerInstance && element.tag==Old"
        }
        deployment * live notNameLive {
            include *
            exclude element!=api
        }
        deployment * live arrowLive {
            include *
            exclude "web -> api"
        }
        deployment shop live relationLive {
            include *
            exclude "relationship.source==element.type==InfrastructureNode"
            exclude "api -> db"
        }
    }
}
