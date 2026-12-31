workspace "Archetypes" {
    !identifiers hierarchical
    model {
        properties {
            structurizr.groupSeparator /
        }
        archetypes {
            person {
                description "Somebody"
                tag "One, tag"
            }
            Outer = softwareSystem {
                description "Not ours"
                tags "Outer, Far" "Remote"
                properties {
                    owner nobody
                }
            }
            partner = outer {
                tags Partner
            }
            device = element {
                metadata "Hardware"
                description "A thing"
                tags Metal
            }
            area = group
            zone = area
            service = container {
                description "Serves"
                technology "Rust"
                tags Service
            }
            service = component {
                technology "Rust module"
            }
            // The same name again: it goes on from what it was.
            service = service {
                tags Second
            }
            store = container {
                technology "SQL"
            }
            host = deploymentNode {
                description "A host"
                technology "Linux"
                tags Host
            }
            balancer = infrastructureNode {
                technology "nginx"
                tags Edge
            }
            -> {
                technology "TCP"
                tags Wire
            }
            calls = -> {
                description "Calls"
            }
            secure = --CALLS-> {
                technology "TLS"
                tags Secure
            }
        }
        // More of them, in a group too.
        zone "North" {
            archetypes {
                late = person {
                    tags Late
                }
            }
            anna = LATE "Anna"
            boris = person "Boris" "" "Own"
            area "Inner" {
                shop = softwareSystem "Shop" {
                    zone "Front" {
                        web = service "Web" {
                            pages = service "Pages"
                            cart = component "Cart"
                            pages --secure-> cart
                        }
                    }
                    db = store "Database" "Keeps" "" "Data"
                    web -> db
                    web.cart --calls-> db "Reads" "ODBC" "Data"
                }
            }
        }
        bank = partner "Bank"
        post = outer "Post" "Letters" "Slow"
        till = device "Till"
        scale = device "Scale" "Heavy" "" "Old"
        anna --secure-> shop.web
        boris -> shop.web "Looks"
        till --Calls-> shop "" ""
        shop.web --secure-> bank
        bank -> post "Asks"

        live = deploymentEnvironment "Live" {
            zone "Rack" {
                one = host "One" {
                    edge = balancer "Edge" {
                        --secure-> shop.web
                    }
                    two = host "Two" "" "BSD" "Small" 3 {
                        containerInstance shop.web
                    }
                }
            }
            three = host "Three" {
                containerInstance shop.db
            }
            one --calls-> three
            shop.web -/> shop.db {
                shop.web --secure-> one.edge
                one.edge -> shop.db
            }
        }
    }
    views {
        systemLandscape all {
            include *
        }
        systemLandscape tagged {
            include element.tag==Outer
            include "element.tag==One, tag"
        }
        systemLandscape noProperties {
            // Structurizr does not hand them on.
            include element.properties[owner]==nobody
            include post
        }
        systemLandscape wires {
            include *
            exclude relationship.tag!=Secure
        }
        container shop inside {
            include *
        }
        component shop.web parts {
            include *
        }
        deployment * live live {
            include *
        }
    }
}
