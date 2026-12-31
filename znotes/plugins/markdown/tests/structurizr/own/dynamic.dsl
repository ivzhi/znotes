workspace "Steps" {
    model {
        user = person "User"
        thing = element "Thing"
        s = softwareSystem "S" {
            w = container "W" {
                x = component "X"
                y = component "Y"
            }
            d = container "D" "" "SQL"
        }
        t = softwareSystem "T" {
            u = container "U"
        }
        visits = user -> w "Visits" "HTTPS"
        user -> w "Calls" "Phone"
        user -> w "Writes" "Phone"
        x -> y "Asks"
        y -> d "Reads"
        w -> u "Sends"
        thing -> s "Runs"
        user -> s "Knows"
        plain = s -> t
        user -> x "Opens"
        y -> u "Tells"
    }
    views {
        dynamic * systems "All of it" {
            user -> s
            user -> s "Knows"
            s -> user "Answers"
            s -> t
            plain "By its name"
            plain
            thing -> s
            title "Systems"
            default
        }
        dynamic s containers {
            user -> w
            user -> w "Calls"
            user -> w "Something else" "Phone"
            w -> user "Rings back" "Phone"
            5: w -> d
            visits "Once more"
            first: w -> t "To the whole"
            autoLayout lr
        }
        dynamic w components {
            user -> x
            x -> y
            y -> d
            y -> u
        }
        dynamic s parallel {
            user -> w "One"
            {
                w -> d "Two"
                d -> w "Three"
            }
            {
                w -> t "Two again"
                {
                    user -> w "Deeper"
                }
                w -> t "Three again"
            }
            user -> w "Two at last"
            {
                {
                    w -> d "Group, first"
                    w -> d "Group, second"
                }
                {
                    w -> t "Group, other"
                }
            }
            user -> w "After the group"
            {
            }
            user -> w "After nothing"
        }
        dynamic s same {
            1: user -> w "Twice"
            1: user -> w "Twice"
            1: user -> w "Not twice"
            user -> w
        }
    }
}
