local modimport = modimport
GLOBAL.setfenv(1, GLOBAL)

modimport("main/postinit")
modimport("main/frontend")
