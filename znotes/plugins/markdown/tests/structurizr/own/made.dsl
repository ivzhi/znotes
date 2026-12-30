workspace "Views are made" {
    model {
        properties {
            "structurizr.groupSeparator" "/"
        }
        user = person "User"
        group "Company" {
            group "Shop" {
                late = softwareSystem "Zoo" {
                    inside = container "Inside"
                }
                early = softwareSystem "Art" {
                    group "Front" {
                        web = container "Web" {
                            page = component "Page" {
                                group "Pages"
                            }
                            page2 = component "Page 2" {
                                group "Pages"
                                group "More"
                            }
                        }
                        app = container "App" {
                            screen = component "Screen"
                        }
                    }
                }
            }
            outside = element "Machine"
        }
        user -> page "Reads"
        page -> inside "Looks"
        outside -> early "Runs"
    }
}
