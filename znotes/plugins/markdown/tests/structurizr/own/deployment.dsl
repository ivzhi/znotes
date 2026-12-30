workspace "Deployment" {
    model {
        properties {
            "structurizr.groupSeparator" "/"
        }
        user = person "User"
        shop = softwareSystem "Shop" "" "Ours" {
            web = container "Web" "Pages" "JS" "Front"
            api = container "API" "Answers" "Rust"
            db = container "Database" "" "PostgreSQL" "Storage" {
                table = component "Table"
            }
        }
        bank = softwareSystem "Bank" "" "External"
        meter = element "Meter" "Hardware"
        user -> web "Visits"
        web -> api "Calls" "JSON" "Sync"
        web -> api "Listens" "WebSocket" "Async"
        api -> table "Reads" "SQL"
        api -> bank "Charges"
        api -> api "Asks itself"

        live = deploymentEnvironment "Live" {
            blue = deploymentGroup "Blue"
            green = deploymentGroup "Green"
            cdn = deploymentNode "CDN" "" "Edge" {
                cache = infrastructureNode "Cache" "Keeps pages" "Varnish" "Fast"
                empty = deploymentNode "Nothing here"
            }
            group "Europe" {
                one = deploymentNode "One" "First" "Linux" "Server" 4 {
                    group "Inside" {
                        docker = deploymentNode "Docker" {
                            instances "1..N"
                            technology "Containers"
                            tags "Boxed" "Again"
                            webBlue = instanceOf web blue "First one"
                            apiBlue = containerInstance api "blue, nobody" {
                                description "Of the blue"
                                tags "Mine"
                                healthCheck "Is up" "https://example.com/health" 60 0
                                -> cache "Fills"
                                properties {
                                    a b
                                }
                            }
                        }
                    }
                }
                two = deploymentNode "Two" {
                    webGreen = instanceOf web "green"
                    apiGreen = instanceOf api "green,blue"
                    instanceOf api "green"
                }
            }
            storage = deploymentNode "Storage" {
                dbLive = instanceOf db "blue,green"
                instanceOf bank
                -> cdn "Backs up" "" "Rare"
                user -> user "Alone"
            }
            deploymentNode "Alone" {
                containerInstance web
                instanceOf db
            }
            one -> two "Beats" "UDP"
            api -> cache "Clears"
            meter -> one "Measures" {
                tags "Watched"
            }
            cache -> meter "Heats"
        }

        test = deploymentEnvironment "Test" {
            proxy = deploymentNode "Proxies" {
                balancer = infrastructureNode "Balancer"
            }
            deploymentNode "Laptop" {
                w = instanceOf web
                a = instanceOf api
                w2 = instanceOf web
                b = softwareSystemInstance bank
            }
            web -/> api "Calls" {
                web -> balancer
                balancer -> api "Passes on" "HTTP"
            }
            a -/> b {
                a -> balancer
            }
        }
        api -> db "Too late for instances"
        !element live {
            deploymentNode "Three" {
                instanceOf web blue
            }
        }
        !element DeploymentNode://Live/Two {
            tags "Found"
        }
    }
    views {
        deployment * live all {
            include *
        }
        deployment shop "Live" ours "Of the shop" {
            include *
            autoLayout lr
        }
        deployment bank live theirs {
            include *
        }
        deployment * test other {
            include *
        }
        deployment * live some {
            include cache apiBlue
        }
        deployment * live node {
            include two
            include meter
        }
        deployment * live originals {
            include web api
            exclude webGreen
        }
        deployment * live less {
            include *
            exclude docker
            exclude "relationship.tag==Async"
            exclude bank
        }
        deployment * live types {
            include element.type==InfrastructureNode element.type==ContainerInstance
            exclude element.tag==Storage
        }
        deployment * live near {
            include "->apiBlue->"
        }
        deployment * live arrows {
            include *
            exclude "*->*"
            include "web->api"
        }
        deployment * live strange {
            include element.parent==two
            include element!=web
            exclude element.tag==Mine
        }
        filtered all include "Storage,Front" storage "Only some"
        filtered all exclude "Async,Rare,Fast" quiet {
            title "Quiet"
        }
        filtered other include "Nobody" none
    }
}
