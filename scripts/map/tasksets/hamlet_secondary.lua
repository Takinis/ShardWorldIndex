local AddTaskSet = AddTaskSet
GLOBAL.setfenv(1, GLOBAL)

AddTaskSet("HAMLET_SECONDARY", {
    name = "HAMLET_SECONDARY",
    location = "cave",
    tasks = { "HamletSecondary" },
    numoptionaltasks = 0,
    valid_start_tasks = { "HamletSecondary" },
    required_prefabs = {},
    set_pieces = {},
    optionaltasks = {},
})
