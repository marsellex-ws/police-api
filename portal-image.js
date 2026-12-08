import {randomBytes} from 'node:crypto';
import sharp from 'sharp';

export async function uploadPortalImage({
  bodyJson,req,HttpError,storageUpload,folder,size,bucket='pd-portal-pictures',format='webp'
}) {
  const {base64} = await bodyJson(req,2_850_000);
  if (typeof base64 !== 'string' || !/^[A-Za-z0-9+/]+={0,2}$/.test(base64))
    throw new HttpError(400,'Не удалось прочитать файл');
  const bytes = Buffer.from(base64,'base64');
  if (bytes.length > 2_097_152) throw new HttpError(413,'Изображение превышает 2 МБ после сжатия');
  let picture;
  try {
    const source = sharp(bytes,{limitInputPixels:16_000_000});
    const {format:inputFormat} = await source.metadata();
    if (!['jpeg','png','webp'].includes(inputFormat)) throw Error('Unsupported format');
    const resized = source.rotate().resize({...size,fit:'inside',withoutEnlargement:true});
    picture = await (format === 'jpeg'
      ? resized.flatten({background:'#19304a'}).jpeg({quality:82})
      : resized.webp({quality:82})).toBuffer();
  } catch {
    throw new HttpError(400,'Выберите исправный файл PNG, JPG или WebP');
  }
  const path = folder+'/'+randomBytes(16).toString('hex')+'.'+(format === 'jpeg' ? 'jpg' : 'webp');
  try {
    const url = await storageUpload(path,picture,'image/'+format,bucket);
    return {path,url};
  } catch {
    throw new HttpError(502,'Хранилище не приняло картинку. Повторите загрузку.');
  }
}
