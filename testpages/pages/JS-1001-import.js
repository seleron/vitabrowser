window.log.push("ext " + getComputedStyle(document.getElementById("p")).color);
document.write("<b id=w>written<\/b>");
window.log.push(document.getElementById("w") ? "w" : "no w");
