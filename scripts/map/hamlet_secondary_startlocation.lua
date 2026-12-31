local AddStartLocation = AddStartLocation
GLOBAL.setfenv(1, GLOBAL)

AddStartLocation("HamletSecondaryStart", {
    name = "HamletSecondaryStart",
    location = "cave",
    start_setpeice = "hamlet_secondary_start",
    start_node = "HamletSecondaryStartRoom",
})
