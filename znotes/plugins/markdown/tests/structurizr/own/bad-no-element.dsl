workspace {
    model {
        a = softwareSystem "A" {
            web = container "Web"
        }
    }
    views {
        systemLandscape {
            include nobody
        }
    }
}
