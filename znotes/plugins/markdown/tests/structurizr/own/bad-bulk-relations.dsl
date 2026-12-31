workspace {
    model {
        a = softwareSystem A
        b = softwareSystem B
        r = a -> b
        !relationships r {
            tags B
        }
    }
}
