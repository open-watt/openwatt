// light.mjs with its identity from the environment (LIGHT_PORT, LIGHT_ID, LIGHT_PASS, LIGHT_DISC); SIGUSR2 toggles it at the device
import { ServerNode } from "@matter/main";
import { OnOffLightDevice } from "@matter/main/devices/on-off-light";
const e = process.env, id = e.LIGHT_ID ?? "light1";
const node = await ServerNode.create({
    id, network: { port: Number(e.LIGHT_PORT ?? 5540) },
    commissioning: { passcode: Number(e.LIGHT_PASS ?? 20202021), discriminator: Number(e.LIGHT_DISC ?? 3840) },
    productDescription: { name: id, deviceType: OnOffLightDevice.deviceType },
    basicInformation: { vendorName: "Test", vendorId: 0xfff1, productName: id, productId: 0x8000, serialNumber: id, uniqueId: id },
});
const light = await node.add(OnOffLightDevice, { id: "onoff" });
light.events.onOff.onOff$Changed.on(v => console.log("LIGHT", v ? "on" : "off"));
node.lifecycle.commissioned.on(() => console.log("LIGHT commissioned"));
node.lifecycle.online.on(() => console.log("LIGHT ready"));
process.on("SIGUSR2", () => light.set({ onOff: { onOff: !light.state.onOff.onOff } }));
await node.start();
