workspace {
model {
p = person P
x = softwareSystem X
s = softwareSystem S {
group G0 {
c0 = container "n0xxxxxxxxxxxxxxxxxxxx" "" "" Mid
}
group G1 {
c1 = container "n1xxxxxxxxxxxxx" "" "" Plain
}
c2 = container "n2xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" "" "" Plain
group G3 {
}
c4 = container "n4xxxxxxx" "" "" Mid
group G6 {
c6 = container "n6xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" "" "" Mid
}
group G7 {
c7 = container "n7xxxxxx" "" "" Plain
}
}
c4 -> c2 "1"
c2 -> x "4"
c7 -> c1 "7"
c6 -> c7 "10"
x -> c4 "11"
p -> c7 "uses 12 w w w w w w w w w w w w w w w w w w w "
x -> c2 "14"
p -> c4 "uses 15 w "
p -> c0 "17"
c7 -> c0 "uses 19 w w w w w w w w w w w w w w w w w "
}
views {
container s {
include *
}
styles {
element Big {
}
element Mid {
fontSize 43
width 56
shape Diamond
}
}
}
}