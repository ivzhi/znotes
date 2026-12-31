workspace "Bulk" {
    !identifiers hierarchical
    model {
        archetypes {
            tls = -> {
                technology "TLS"
                tags "Secure"
                properties {
                    port 443
                }
            }
        }
        clerk = person "Clerk"
        guest = person "Guest" "" "Far"
        shop = softwareSystem "Shop" {
            api = container "API" "Old words" "Rust" {
                orders = component "Orders" "" "Rust"
                stock = component "Stock" "" "Go"
            }
            db = container "Database" "" "SQL"
            web = container "Web"
            !elements "element.parent==api" {
                description "A part"
                technology "Rust 2"
                tag "Part, Small"
                url https://example.com
                perspectives {
                    Security "Good"
                }
                properties {
                    owner A
                }
                this -> db "Reads" "ODBC" "Data" {
                    tags "Slow"
                    properties {
                        rate low
                    }
                }
                clerk -> this "Looks at"
                -> web "Tells"
                guest --tls-> this "Asks" "" "Rare"
                guest --tls-> db "Peeks" "SSH"
            }
            group "Late" {
                !elements "element.parent==api && element.technology==Rust 2" {
                    properties {
                        owner B
                    }
                }
            }
        }
        !element shop.api.stock {
            properties {
                owner C
            }
        }
        bank = softwareSystem "Bank"
        !elements "shop || clerk" {
            tags "Known"
            technology "Not for them"
        }
        !elements "element.type==Person"
        !elements shop.db {
            -> bank "Reports"
            shop.web -> this "Fills"
        }
        !relationships "relationship.source==shop.api.orders || relationship.properties[port]==443" {
            tags "Red" "Blue, Green"
            properties {
                rate high
            }
            url https://example.com
        }
        !relationships "*->*" {
            tag "Every"
        }
        live = deploymentEnvironment "Live" {
            one = deploymentNode "One" {
                a = containerInstance shop.api
                w = containerInstance shop.web
                containerInstance shop.db
                edge = infrastructureNode "Edge"
                !elements "element.type==InfrastructureNode" {
                    technology "nginx"
                    this -> w "Routes"
                }
            }
            shop.web -> one.edge "Logs" "UDP" "Logs"
            shop.db -> one.edge "Logs"
            !elements "element.type==ContainerInstance" {
                tags "Running"
                -> live.one.edge "Beats"
            }
            !relationships "relationship.destination==element.type==InfrastructureNode" {
                tags "Watch"
            }
            // One of two that the same line has made.
            deploymentNode "Two" {
                containerInstance shop.web
            }
            shop.web -> one.edge "Again"
            !relationships "relationship.source==one.w && relationship.destination==one.edge" {
                tags "Only"
            }
        }
    }
    views {
        systemLandscape all {
            include *
        }
        component shop.api parts {
            include *
        }
        component shop.api owners {
            include element.properties[owner]==B
            include element.properties[owner]==A
        }
        component shop.api ownerC {
            include element.properties[owner]==C
        }
        component shop.api high {
            include *
            exclude "relationship.properties[rate]==high"
        }
        component shop.api low {
            include *
            exclude "relationship.properties[rate]==low"
        }
        component shop.api secure {
            include *
            exclude relationship.tag!=Secure
        }
        component shop.api rare {
            include *
            exclude relationship.tag!=Rare
        }
        component shop.api blue {
            include *
            exclude relationship.tag!=Blue,Every
        }
        component shop.api slow {
            include *
            exclude relationship.tag==Slow
        }
        deployment * live live {
            include *
        }
        deployment * live only {
            include *
            exclude relationship.tag!=Only
        }
        deployment * live watch {
            include *
            exclude relationship.tag==Watch
        }
    }
}
