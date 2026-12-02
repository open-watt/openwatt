module driver.can;

version (can):

version (linux)
{
    import driver.linux.can;
    alias CANDriverModule = LinuxSocketCANModule;
}
