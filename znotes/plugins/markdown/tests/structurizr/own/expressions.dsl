workspace "Expressions" {
    model {
        customer = person "Customer" "Buys" "External"
        clerk = person "Clerk" "" "Staff,Internal"
        shop = softwareSystem "Shop" "Sells" {
            web = container "Web" "Pages" "JS" "Front"
            api = container "API" "" "Rust" "Back" {
                orders = component "Orders" "Takes orders" "Rust"
                stock = component "Stock" "" "Rust" "Important"
                orders -> stock "Asks"
            }
            db = container "Database" "" "PostgreSQL" "Back,Storage"
        }
        bank = softwareSystem "Bank" "" "External"
        mail = softwareSystem "Mail" "" "External"
        thing = element "Terminal" "Hardware" "In the shop" "Metal"

        customer -> web "Visits" "HTTPS" "Outside"
        clerk -> web "Uses"
        web -> orders "Calls" "JSON"
        paid = orders -> bank "Charges" "HTTPS" "Outside,Money"
        stock -> db "Reads"
        api -> db "Writes" "SQL"
        bank -> mail "Sends"
        mail -> customer "Delivers" "" "Outside"
        thing -> bank "Is served by"
        clerk -> thing "Touches"
    }
    views {
        systemLandscape everything {
            include *
        }
        systemLandscape byTag {
            include element.tag==External
            exclude relationship.tag==Money
        }
        systemLandscape notTag {
            include *
            exclude element.tag!=External
        }
        systemLandscape byType {
            include element.type==Person element.type==SoftwareSystem
            exclude "* -> bank"
        }
        systemLandscape both {
            include "->bank->"
        }
        systemContext shop reluctant "Only its own relationships" {
            include *?
        }
        systemContext shop before {
            include "->shop"
        }
        systemContext shop behind {
            include "shop->"
        }
        systemContext shop alone {
        }
        container shop usual {
            include *
            exclude "relationship.source==clerk"
        }
        container shop byParent {
            include element.parent==shop
            include customer
            exclude db
        }
        container shop between {
            include "customer -> web"
            include web customer
            exclude "customer -> web"
        }
        container shop relation {
            include web api bank
            exclude paid
        }
        container shop back {
            include *
            exclude "element.tag==Back,Storage"
            exclude relationship.tag!=Outside
        }
        component api inside {
            include *
        }
        component api reluctantly {
            include *?
        }
        component api chosen {
            include orders stock db
            include "relationship.destination==db"
            exclude "element!=stock"
        }
        component api couplings {
            include "->element.tag==Important->"
        }
    }
}
