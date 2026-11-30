const { app, core, imaging } = require("photoshop");

module.exports = {
    commands: {
        async invert() {
            const layerID = app.activeDocument.activeLayers[0].id;
            await core.executeAsModal(async () => {
                const { imageData } = await imaging.getPixels({ layerID });
                let inverted;
                try {
                    const pixels = await imageData.getData();
                    for (let offset = 0; offset < pixels.length; offset += 4) {
                        pixels[offset] = 255 - pixels[offset];
                        pixels[offset + 1] = 255 - pixels[offset + 1];
                        pixels[offset + 2] = 255 - pixels[offset + 2];
                    }
                    inverted = await imaging.createImageDataFromBuffer(pixels, {
                        width: imageData.width,
                        height: imageData.height,
                        components: 4,
                        colorSpace: "RGB"
                    });
                    await imaging.putPixels({ layerID, imageData: inverted, replace: true });
                } finally {
                    inverted?.dispose();
                    imageData.dispose();
                }
            }, { commandName: "Invert RGB" });
        }
    }
};
